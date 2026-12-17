// SPDX-License-Identifier: GPL-2.0-only
#ifndef OPENNPU_MEM_UAPI_H
#define OPENNPU_MEM_UAPI_H

#ifdef __KERNEL__
#include <linux/ioctl.h>
#include <linux/types.h>
#else
#include <linux/types.h>
#include <stdint.h>
#include <sys/ioctl.h>
#endif

/* Hardware Segment MMU geometry (must match opennpu_axi4_seg_mmu.sv) */
#define OPENNPU_SEG_SHIFT      24U
#define OPENNPU_SEG_SIZE       (1ULL << OPENNPU_SEG_SHIFT) /* 16 MiB */
#define OPENNPU_SEG_MASK       (OPENNPU_SEG_SIZE - 1ULL)
#define OPENNPU_MAX_SLOTS      256U
#define OPENNPU_OS_MIN_AVAIL_BYTES (512ULL * 1024ULL * 1024ULL) /* 512 MiB OS safety watermark */

#define OPENNPU_PA_W_ZCU102    40U
#define OPENNPU_PA_W_VU13P     48U

/* Pool provenance tags */
#define OPENNPU_POOL_NONE      0U
#define OPENNPU_POOL_LOW_CMA   1U /* Low DDR < 2 GiB via dma_alloc_attrs */
#define OPENNPU_POOL_LOW_PAGE  2U /* Low DDR < 2 GiB via alloc_pages/alloc_contig_range */
#define OPENNPU_POOL_HIGH_DDR  3U /* High DDR >= 0x8_0000_0000 via alloc_contig_range/alloc_pages */

/* Slot attribute flags */
#define OPENNPU_SLOT_FLAG_RO   (1U << 0) /* Weight / read-only segment (sync once at load) */

/* Cache sync direction */
#define OPENNPU_SYNC_TO_DEVICE 0U /* CPU -> NPU DDR (clean cache before NPU read) */
#define OPENNPU_SYNC_TO_CPU    1U /* NPU DDR -> CPU (invalidate cache before CPU read) */

struct opennpu_alloc_req {
    __u32 num_slots;       /* Requested 16 MiB slots (1..256) */
    __u32 ro_slots;        /* First ro_slots (0..num_slots) marked OPENNPU_SLOT_FLAG_RO */
    __u32 pa_w;            /* Target PA_W (40 for ZCU102, 48 for VU13P) */
    __u32 flags;           /* Reserved (must be 0) */
    __u32 allocated_slots; /* Out: actual slots allocated */
};

struct opennpu_slot_info {
    __u64 phys_addr;       /* Strictly 16 MiB-aligned physical address ((pa & 0xFFFFFF) == 0) */
    __u64 dma_addr;        /* DMA handle passed to dma_sync_single_for_* */
    __u32 slot_idx;        /* Virtual segment slot index (0..255 -> VA[31:24]) */
    __u32 pool_kind;       /* OPENNPU_POOL_* */
    __u32 flags;           /* OPENNPU_SLOT_FLAG_* */
    __u32 mmu_entry;       /* Pre-encoded 0x400..0x7FF MMU table word */
};

struct opennpu_slot_table {
    __u32 count;           /* Out: number of valid entries in slots[] */
    __u32 pa_w;            /* Out: active PA_W */
    struct opennpu_slot_info slots[OPENNPU_MAX_SLOTS];
};

struct opennpu_sync_req {
    __u32 slot_idx;        /* Target slot index (0..count-1) */
    __u32 dir;             /* OPENNPU_SYNC_TO_DEVICE or OPENNPU_SYNC_TO_CPU */
    __u32 offset;          /* Byte offset within 16 MiB slot */
    __u32 size;            /* Byte count (offset + size <= 16 MiB) */
};

#define OPENNPU_MEM_IOC_MAGIC      'T'
#define OPENNPU_MEM_IOC_ALLOC      _IOWR(OPENNPU_MEM_IOC_MAGIC, 0x01, struct opennpu_alloc_req)
#define OPENNPU_MEM_IOC_GET_SLOTS  _IOR(OPENNPU_MEM_IOC_MAGIC,  0x02, struct opennpu_slot_table)
#define OPENNPU_MEM_IOC_SYNC       _IOW(OPENNPU_MEM_IOC_MAGIC,  0x03, struct opennpu_sync_req)
#define OPENNPU_MEM_IOC_FREE       _IO(OPENNPU_MEM_IOC_MAGIC,   0x04)
#define OPENNPU_MEM_IOC_DMA_BEGIN  _IO(OPENNPU_MEM_IOC_MAGIC,   0x05) /* Arm driver quarantine before PL DMA start */
#define OPENNPU_MEM_IOC_DMA_END    _IO(OPENNPU_MEM_IOC_MAGIC,   0x06) /* Disarm after confirmed PL DMA quiescence */

/*
 * Encode a 16 MiB-aligned physical address into a 32-bit opennpu_axi4_seg_mmu table entry:
 *   [31]    = valid (1)
 *   [30]    = ro    (read-only write-protect bit)
 *   [29:24] = 0     (reserved, must be 0)
 *   [23:0]  = PA[47:24] (high bits above PA_W-1 must be 0)
 * Returns 0 on success, -1 on alignment or PA_W violation.
 */
static inline int opennpu_encode_mmu_entry(
    __u64 phys_addr,
    int read_only,
    __u32 pa_w,
    __u32 *out_entry
) {
    __u64 pa_limit;
    __u64 base_hi;
    if (!out_entry || pa_w < 32U || pa_w > 48U) {
        return -1;
    }
    if ((phys_addr & OPENNPU_SEG_MASK) != 0ULL) {
        return -1;
    }
    pa_limit = (1ULL << pa_w);
    if (phys_addr >= pa_limit) {
        return -1;
    }
    base_hi = phys_addr >> OPENNPU_SEG_SHIFT;
    if ((base_hi & ~0xFFFFFFULL) != 0ULL) {
        return -1;
    }
    *out_entry = (1U << 31) | ((read_only ? 1U : 0U) << 30) | (__u32)base_hi;
    return 0;
}

/*
 * Overflow-safe OS safety watermark check: returns 1 iff allocating `req_pages`
 * leaves at least `min_avail_pages` (512 MiB = 131,072 4 KiB pages) available.
 */
static inline int opennpu_has_os_headroom(
    __u64 avail_pages,
    __u64 req_pages,
    __u64 min_avail_pages
) {
    if (avail_pages < min_avail_pages) {
        return 0;
    }
    return ((avail_pages - min_avail_pages) >= req_pages) ? 1 : 0;
}

#endif /* OPENNPU_MEM_UAPI_H */
