// SPDX-License-Identifier: GPL-2.0-only
/*
 * opennpu_mem.c — 3-Pool 16 MiB-Aligned Segment Memory Allocator for OpenNPU
 * Target kernel: Linux 5.15.0-1015-xilinx-zynqmp (ZCU102 4 GiB DDR: Low 2 GiB + High 2 GiB)
 *
 * Strictly uses ONLY symbols verified exported in ZCU102 Module.symvers:
 *   - dma_set_mask_and_coherent, dma_alloc_attrs, dma_free_attrs, dma_mmap_attrs
 *   - alloc_pages, __free_pages, alloc_contig_range, free_contig_range
 *   - dma_map_page_attrs, dma_unmap_page_attrs
 *   - dma_sync_single_for_device, dma_sync_single_for_cpu
 *   - remap_pfn_range, misc_register, misc_deregister, si_mem_available
 * (NEVER uses alloc_contig_pages, which is NOT exported on 5.15.0-1015-xilinx-zynqmp.)
 *
 * Board-contract OOM safety (NO-REBOOT red line):
 *   - Every allocation across all 3 pools uses soft-reclaim flags
 *     (GFP_KERNEL | __GFP_NOWARN | __GFP_NORETRY) to avoid OOM-killer
 *     invocation and unbounded retry loops while permitting orderly compaction.
 *   - Serializes OPENNPU_MEM_IOC_ALLOC via a module-global mutex and enforces a
 *     >= 512 MiB (131,072 4 KiB pages) OS safety watermark via si_mem_available()
 *     before each 16 MiB slot (and before 32 MiB CMA over-alloc and each contig
 *     scan step), stopping gracefully with partial-slot return.
 *   - Tracks active user VMA mappings (active_mmaps) and rejects IOC_FREE with
 *     -EBUSY while any slot remains mmap'd; newly mapped streaming slots are
 *     synced to CPU ownership immediately after dma_map_page_attrs().
 */

#include <linux/atomic.h>
#include <linux/bitmap.h>
#include <linux/dma-mapping.h>
#include <linux/fs.h>
#include <linux/gfp.h>
#include <linux/list.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/pfn.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/uaccess.h>
#include <linux/version.h>
#include <linux/vmalloc.h>
#include <asm/barrier.h>

#include "opennpu_mem_uapi.h"

#define OPENNPU_DEV_NAME       "opennpu_mem"
#define OPENNPU_SEG_PAGES      (OPENNPU_SEG_SIZE >> PAGE_SHIFT) /* 4096 pages @ 4 KiB */
#define OPENNPU_SEG_ORDER      (OPENNPU_SEG_SHIFT - PAGE_SHIFT) /* order 12 @ 4 KiB */
#define OPENNPU_OS_MIN_AVAIL_PAGES ((unsigned long)(OPENNPU_OS_MIN_AVAIL_BYTES >> PAGE_SHIFT)) /* 131,072 @ 4 KiB */
#define OPENNPU_HIGH_DDR_BASE  0x800000000ULL                   /* ZCU102 High DDR 32 GiB */
#define OPENNPU_HIGH_DDR_END   0x880000000ULL                   /* ZCU102 High DDR 34 GiB */

enum opennpu_alloc_method {
    OPENNPU_METHOD_NONE = 0,
    OPENNPU_METHOD_DMA_CMA,
    OPENNPU_METHOD_ORDER_PAGES,
    OPENNPU_METHOD_CONTIG_RANGE
};

struct opennpu_slot_rec {
    enum opennpu_alloc_method method;
    u32        pool_kind;
    u32        flags;
    u64        phys_addr;     /* Strictly 16 MiB-aligned PA exposed to MMU */
    dma_addr_t dma_addr;      /* Verified identity-mapped 16 MiB-aligned DMA address */
    bool       dma_mapped;    /* True when streaming dma_map_page_attrs is active */
    /* Backing allocation handles for exact teardown & mmap */
    void      *cma_cpu;
    dma_addr_t cma_dma_raw;
    size_t     cma_size;
    size_t     cma_offset;    /* Byte offset inside cma_cpu/cma_dma_raw to 16 MiB boundary */
    struct page *page;
    unsigned long pfn_start;
};

struct opennpu_file_ctx {
    struct mutex         lock;
    struct list_head     quarantine_node;
    atomic_t             active_mmaps;
    bool                 dma_active;
    bool                 alloc_pending;
    u32                  pa_w;
    u32                  count;
    struct opennpu_slot_rec slots[OPENNPU_MAX_SLOTS];
};

static struct miscdevice opennpu_miscdev;
static DEFINE_MUTEX(opennpu_alloc_global_lock);
static DEFINE_MUTEX(opennpu_quarantine_lock);
static DEFINE_SPINLOCK(opennpu_owned_lock);
static LIST_HEAD(opennpu_quarantined_list);
static u64 opennpu_dmamask = DMA_BIT_MASK(40);

/*
 * Module-global tracker of 16 MiB segments currently owned by ANY open or
 * quarantined FD. Checked in O(1) before alloc_contig_range() so concurrent
 * multi-FD allocations (e.g., 4 FDs in opennpu-llama or 77 FDs in resident
 * chains) NEVER call start_isolate_page_range() on already-owned or
 * quarantined DMA segments.
 */
#define OPENNPU_LOW_DDR_SEGS    128U /* 0x0000_0000 .. 0x8000_0000 (2 GiB) */
#define OPENNPU_HIGH_DDR_SEGS   128U /* 0x8_0000_0000 .. 0x8_8000_0000 (2 GiB) */
#define OPENNPU_OWNED_EXTRA_CAP 256U /* Arbitrary >40-bit VU13P segments */
static DECLARE_BITMAP(opennpu_owned_low, OPENNPU_LOW_DDR_SEGS);
static DECLARE_BITMAP(opennpu_owned_high, OPENNPU_HIGH_DDR_SEGS);
static u64 opennpu_owned_extra[OPENNPU_OWNED_EXTRA_CAP];
static u32 opennpu_owned_extra_cnt;

static bool opennpu_owned_is_set(u64 pa)
{
    unsigned long flags;
    bool owned = false;

    if ((pa & OPENNPU_SEG_MASK) != 0ULL)
        return true;

    spin_lock_irqsave(&opennpu_owned_lock, flags);
    if (pa < 0x80000000ULL) {
        owned = test_bit((unsigned long)(pa >> OPENNPU_SEG_SHIFT), opennpu_owned_low);
    } else if (pa >= OPENNPU_HIGH_DDR_BASE && pa < OPENNPU_HIGH_DDR_END) {
        owned = test_bit((unsigned long)((pa - OPENNPU_HIGH_DDR_BASE) >> OPENNPU_SEG_SHIFT),
                         opennpu_owned_high);
    } else {
        u32 i;
        for (i = 0; i < opennpu_owned_extra_cnt; ++i) {
            if (opennpu_owned_extra[i] == pa) {
                owned = true;
                break;
            }
        }
    }
    spin_unlock_irqrestore(&opennpu_owned_lock, flags);
    return owned;
}

static void opennpu_owned_set(u64 pa)
{
    unsigned long flags;

    if ((pa & OPENNPU_SEG_MASK) != 0ULL)
        return;

    spin_lock_irqsave(&opennpu_owned_lock, flags);
    if (pa < 0x80000000ULL) {
        set_bit((unsigned long)(pa >> OPENNPU_SEG_SHIFT), opennpu_owned_low);
    } else if (pa >= OPENNPU_HIGH_DDR_BASE && pa < OPENNPU_HIGH_DDR_END) {
        set_bit((unsigned long)((pa - OPENNPU_HIGH_DDR_BASE) >> OPENNPU_SEG_SHIFT),
                opennpu_owned_high);
    } else {
        u32 i;
        bool found = false;
        for (i = 0; i < opennpu_owned_extra_cnt; ++i) {
            if (opennpu_owned_extra[i] == pa) {
                found = true;
                break;
            }
        }
        if (!found && opennpu_owned_extra_cnt < OPENNPU_OWNED_EXTRA_CAP)
            opennpu_owned_extra[opennpu_owned_extra_cnt++] = pa;
    }
    spin_unlock_irqrestore(&opennpu_owned_lock, flags);
}

static void opennpu_owned_clear(u64 pa)
{
    unsigned long flags;

    if ((pa & OPENNPU_SEG_MASK) != 0ULL)
        return;

    spin_lock_irqsave(&opennpu_owned_lock, flags);
    if (pa < 0x80000000ULL) {
        clear_bit((unsigned long)(pa >> OPENNPU_SEG_SHIFT), opennpu_owned_low);
    } else if (pa >= OPENNPU_HIGH_DDR_BASE && pa < OPENNPU_HIGH_DDR_END) {
        clear_bit((unsigned long)((pa - OPENNPU_HIGH_DDR_BASE) >> OPENNPU_SEG_SHIFT),
                  opennpu_owned_high);
    } else {
        u32 i;
        for (i = 0; i < opennpu_owned_extra_cnt; ++i) {
            if (opennpu_owned_extra[i] == pa) {
                opennpu_owned_extra[i] = opennpu_owned_extra[--opennpu_owned_extra_cnt];
                break;
            }
        }
    }
    spin_unlock_irqrestore(&opennpu_owned_lock, flags);
}

/* Validate every single PFN in [start_pfn, start_pfn + nr_pages) is valid non-reserved RAM in one zone */
static bool opennpu_pfn_range_valid_ram(unsigned long start_pfn, unsigned long nr_pages)
{
    unsigned long pfn;
    struct page *pg0;
    struct zone *z0;

    if (nr_pages == 0 || !pfn_valid(start_pfn))
        return false;
    pg0 = pfn_to_page(start_pfn);
    if (PageReserved(pg0))
        return false;
    z0 = page_zone(pg0);
    for (pfn = start_pfn + 1; pfn < start_pfn + nr_pages; ++pfn) {
        struct page *pg;
        if (!pfn_valid(pfn))
            return false;
        pg = pfn_to_page(pfn);
        if (PageReserved(pg) || page_zone(pg) != z0)
            return false;
    }
    return true;
}

static bool opennpu_addr_aligned_direct(u64 pa, dma_addr_t dma, u32 pa_w)
{
    u64 d = (u64)dma;
    u64 limit = (1ULL << pa_w);
    if ((pa & OPENNPU_SEG_MASK) != 0ULL)
        return false;
    if ((d & OPENNPU_SEG_MASK) != 0ULL)
        return false;
    if (d != pa) /* Require direct identity-mapped DMA (no IOMMU/SMMU remapping) */
        return false;
    if (pa >= limit)
        return false;
    return true;
}

static void opennpu_free_slot(struct device *dev, struct opennpu_slot_rec *s)
{
    u64 pa;

    if (!s || s->method == OPENNPU_METHOD_NONE)
        return;

    pa = s->phys_addr;

    switch (s->method) {
    case OPENNPU_METHOD_DMA_CMA:
        if (s->cma_cpu)
            dma_free_attrs(dev, s->cma_size, s->cma_cpu, s->cma_dma_raw, 0);
        break;
    case OPENNPU_METHOD_ORDER_PAGES:
        if (s->dma_mapped) {
            dma_unmap_page_attrs(dev, s->dma_addr, OPENNPU_SEG_SIZE,
                                 DMA_BIDIRECTIONAL, 0);
        }
        if (s->page)
            __free_pages(s->page, OPENNPU_SEG_ORDER);
        break;
    case OPENNPU_METHOD_CONTIG_RANGE:
        if (s->dma_mapped) {
            dma_unmap_page_attrs(dev, s->dma_addr, OPENNPU_SEG_SIZE,
                                 DMA_BIDIRECTIONAL, 0);
        }
        if (s->pfn_start)
            free_contig_range(s->pfn_start, OPENNPU_SEG_PAGES);
        break;
    default:
        break;
    }
    /* Clear ownership ONLY after pages are returned (quarantined slots stay marked). */
    opennpu_owned_clear(pa);
    memset(s, 0, sizeof(*s));
}

/*
 * Caller MUST hold opennpu_alloc_global_lock followed by ctx->lock so page
 * return and owned-bitmap clear are atomic with respect to concurrent
 * allocations on other FDs (prevents an allocated PA's owned bit from being
 * cleared by an earlier owner returning pages).
 */
static void opennpu_free_all_locked(struct device *dev, struct opennpu_file_ctx *ctx)
{
    u32 i;
    lockdep_assert_held(&opennpu_alloc_global_lock);
    lockdep_assert_held(&ctx->lock);
    for (i = 0; i < ctx->count; ++i)
        opennpu_free_slot(dev, &ctx->slots[i]);
    ctx->count = 0;
}

/*
 * Derive verified contiguous physical address from a dma_alloc_attrs() CPU pointer.
 * On ARM64, coherent DMA allocations may be vmalloc-remapped (where virt_to_phys() is invalid),
 * so we resolve via vmalloc_to_page() when is_vmalloc_addr(cpu) and verify physical contiguity
 * across the entire allocation.
 */
static bool opennpu_cma_cpu_to_phys(void *cpu, size_t len, u64 *out_pa)
{
    u64 base_pa;
    size_t off;

    if (!cpu || len == 0 || (len & (PAGE_SIZE - 1)) != 0)
        return false;

    if (is_vmalloc_addr(cpu)) {
        struct page *p0 = vmalloc_to_page(cpu);
        if (!p0)
            return false;
        base_pa = (u64)page_to_phys(p0);
        for (off = PAGE_SIZE; off < len; off += PAGE_SIZE) {
            struct page *pi = vmalloc_to_page((u8 *)cpu + off);
            if (!pi || (u64)page_to_phys(pi) != base_pa + off)
                return false;
        }
    } else if (virt_addr_valid(cpu)) {
        base_pa = (u64)virt_to_phys(cpu);
    } else {
        return false;
    }
    *out_pa = base_pa;
    return true;
}

/*
 * Pool 1: Coherent Low CMA via dma_alloc_attrs (attrs=0 for page-verified PA + dma_mmap_attrs).
 * ZCU102 CMA starts at 0x3640_0000 (4 MiB-aligned, NOT 16 MiB-aligned!).
 * When a 16 MiB allocation is misaligned, we over-allocate 32 MiB and slice the
 * strictly 16 MiB-aligned window, verifying both PA and DMA alignment + identity mapping.
 */
static bool opennpu_os_headroom_ok(unsigned long req_pages)
{
    long avail = si_mem_available();
    u64 avail_u64 = (avail > 0) ? (u64)avail : 0ULL;
    return opennpu_has_os_headroom(avail_u64, (u64)req_pages,
                                   (u64)OPENNPU_OS_MIN_AVAIL_PAGES) != 0;
}

static int opennpu_try_alloc_cma(struct device *dev, u32 pa_w, struct opennpu_slot_rec *out)
{
    dma_addr_t raw_dma = 0;
    u64 raw_pa = 0;
    void *cpu = dma_alloc_attrs(dev, OPENNPU_SEG_SIZE, &raw_dma,
                                GFP_KERNEL | __GFP_NOWARN | __GFP_NORETRY, 0);
    if (cpu) {
        if (opennpu_cma_cpu_to_phys(cpu, OPENNPU_SEG_SIZE, &raw_pa) &&
            opennpu_addr_aligned_direct(raw_pa, raw_dma, pa_w)) {
            out->method      = OPENNPU_METHOD_DMA_CMA;
            out->pool_kind   = OPENNPU_POOL_LOW_CMA;
            out->phys_addr   = raw_pa;
            out->dma_addr    = raw_dma;
            out->dma_mapped  = false;
            out->cma_cpu     = cpu;
            out->cma_dma_raw = raw_dma;
            out->cma_size    = OPENNPU_SEG_SIZE;
            out->cma_offset  = 0;
            return 0;
        }
        dma_free_attrs(dev, OPENNPU_SEG_SIZE, cpu, raw_dma, 0);
    }

    /* Fallback: over-allocate 32 MiB only if OS >= 512 MiB headroom holds */
    if (!opennpu_os_headroom_ok(OPENNPU_SEG_PAGES * 2UL))
        return -ENOMEM;

    cpu = dma_alloc_attrs(dev, OPENNPU_SEG_SIZE * 2ULL, &raw_dma,
                          GFP_KERNEL | __GFP_NOWARN | __GFP_NORETRY, 0);
    if (!cpu)
        return -ENOMEM;

    {
        u64 aligned;
        size_t off;
        dma_addr_t aligned_dma;

        if (!opennpu_cma_cpu_to_phys(cpu, OPENNPU_SEG_SIZE * 2ULL, &raw_pa)) {
            dma_free_attrs(dev, OPENNPU_SEG_SIZE * 2ULL, cpu, raw_dma, 0);
            return -ENOMEM;
        }
        aligned = (raw_pa + OPENNPU_SEG_MASK) & ~OPENNPU_SEG_MASK;
        off = (size_t)(aligned - raw_pa);
        aligned_dma = raw_dma + (dma_addr_t)off;

        if ((u64)off + OPENNPU_SEG_SIZE > (OPENNPU_SEG_SIZE * 2ULL) ||
            !opennpu_addr_aligned_direct(aligned, aligned_dma, pa_w)) {
            dma_free_attrs(dev, OPENNPU_SEG_SIZE * 2ULL, cpu, raw_dma, 0);
            return -ENOMEM;
        }
        out->method      = OPENNPU_METHOD_DMA_CMA;
        out->pool_kind   = OPENNPU_POOL_LOW_CMA;
        out->phys_addr   = aligned;
        out->dma_addr    = aligned_dma;
        out->dma_mapped  = false;
        out->cma_cpu     = cpu;
        out->cma_dma_raw = raw_dma;
        out->cma_size    = OPENNPU_SEG_SIZE * 2ULL;
        out->cma_offset  = off;
    }
    return 0;
}

/*
 * Pool 2: Order-12 (16 MiB) buddy allocator via alloc_pages (when MAX_ORDER > 12).
 * Buddy order-12 blocks are naturally 16 MiB-aligned; streaming DMA mapped with DMA_BIDIRECTIONAL.
 */
static int opennpu_try_alloc_order12(struct device *dev, u32 pa_w, struct opennpu_slot_rec *out)
{
/* Older kernels count orders. Newer ones publish the largest valid order. */
#if (defined(MAX_ORDER) && MAX_ORDER > 12) || (defined(MAX_PAGE_ORDER) && MAX_PAGE_ORDER >= 12)
    struct page *pg;
    u64 pa;
    dma_addr_t dma;

    pg = alloc_pages(GFP_KERNEL | __GFP_NOWARN | __GFP_NORETRY | __GFP_COMP,
                     OPENNPU_SEG_ORDER);
    if (!pg)
        return -ENOMEM;

    pa = (u64)page_to_phys(pg);
    dma = dma_map_page_attrs(dev, pg, 0, OPENNPU_SEG_SIZE, DMA_BIDIRECTIONAL, 0);
    if (dma_mapping_error(dev, dma)) {
        __free_pages(pg, OPENNPU_SEG_ORDER);
        return -ENOMEM;
    }
    if (!opennpu_addr_aligned_direct(pa, dma, pa_w)) {
        dma_unmap_page_attrs(dev, dma, OPENNPU_SEG_SIZE, DMA_BIDIRECTIONAL, 0);
        __free_pages(pg, OPENNPU_SEG_ORDER);
        return -ENOMEM;
    }
    /* Establish explicit CPU ownership before userspace writes via mmap */
    dma_sync_single_for_cpu(dev, dma, OPENNPU_SEG_SIZE, DMA_BIDIRECTIONAL);

    out->method     = OPENNPU_METHOD_ORDER_PAGES;
    out->pool_kind  = (pa >= OPENNPU_HIGH_DDR_BASE) ? OPENNPU_POOL_HIGH_DDR : OPENNPU_POOL_LOW_PAGE;
    out->phys_addr  = pa;
    out->dma_addr   = dma;
    out->dma_mapped = true;
    out->page       = pg;
    return 0;
#else
    (void)dev;
    (void)pa_w;
    (void)out;
    return -ENOSPC;
#endif
}

/*
 * Pool 3: High DDR (0x8_0000_0000..0x8_7FFF_FFFF) & Low Non-CMA via alloc_contig_range().
 * Scans strictly 16 MiB-aligned PFNs, preserving exhausted cursors across iterations.
 */
static int opennpu_try_alloc_contig_scan(
    struct device *dev,
    u64 scan_start_pa,
    u64 scan_end_pa,
    u32 pa_w,
    u32 pool_kind,
    u64 *cursor_pa,
    struct opennpu_slot_rec *out
)
{
    u64 pa;
    u64 limit_pa = (1ULL << pa_w);

    if (scan_end_pa > limit_pa)
        scan_end_pa = limit_pa;
    if (*cursor_pa >= scan_end_pa)
        return -ENOMEM;

    pa = (*cursor_pa < scan_start_pa) ? scan_start_pa : *cursor_pa;
    pa = (pa + OPENNPU_SEG_MASK) & ~OPENNPU_SEG_MASK;

    for (; pa + OPENNPU_SEG_SIZE <= scan_end_pa; pa += OPENNPU_SEG_SIZE) {
        unsigned long start_pfn = (unsigned long)(pa >> PAGE_SHIFT);
        struct page *pg;
        dma_addr_t dma;
        int rc;

        cond_resched();

        /* O(1) skip for segments already owned by any live or quarantined FD */
        if (opennpu_owned_is_set(pa))
            continue;

        if (!opennpu_os_headroom_ok(OPENNPU_SEG_PAGES))
            return -EDQUOT;

        if (!opennpu_pfn_range_valid_ram(start_pfn, OPENNPU_SEG_PAGES))
            continue;

        rc = alloc_contig_range(start_pfn, start_pfn + OPENNPU_SEG_PAGES,
                                MIGRATE_MOVABLE,
                                GFP_KERNEL | __GFP_NOWARN | __GFP_NORETRY);
        if (rc != 0)
            continue;

        pg = pfn_to_page(start_pfn);
        dma = dma_map_page_attrs(dev, pg, 0, OPENNPU_SEG_SIZE, DMA_BIDIRECTIONAL, 0);
        if (dma_mapping_error(dev, dma)) {
            free_contig_range(start_pfn, OPENNPU_SEG_PAGES);
            continue;
        }
        if (!opennpu_addr_aligned_direct(pa, dma, pa_w)) {
            dma_unmap_page_attrs(dev, dma, OPENNPU_SEG_SIZE, DMA_BIDIRECTIONAL, 0);
            free_contig_range(start_pfn, OPENNPU_SEG_PAGES);
            continue;
        }
        /* Establish explicit CPU ownership before userspace writes via mmap */
        dma_sync_single_for_cpu(dev, dma, OPENNPU_SEG_SIZE, DMA_BIDIRECTIONAL);

        out->method     = OPENNPU_METHOD_CONTIG_RANGE;
        out->pool_kind  = pool_kind;
        out->phys_addr  = pa;
        out->dma_addr   = dma;
        out->dma_mapped = true;
        out->pfn_start  = start_pfn;
        *cursor_pa      = pa + OPENNPU_SEG_SIZE;
        return 0;
    }
    *cursor_pa = scan_end_pa;
    return -ENOMEM;
}

static int opennpu_open(struct inode *inode, struct file *filp)
{
    struct opennpu_file_ctx *ctx;
    (void)inode;

    ctx = kzalloc(sizeof(*ctx), GFP_KERNEL);
    if (!ctx)
        return -ENOMEM;

    mutex_init(&ctx->lock);
    INIT_LIST_HEAD(&ctx->quarantine_node);
    atomic_set(&ctx->active_mmaps, 0);
    ctx->dma_active = false;
    ctx->pa_w = OPENNPU_PA_W_ZCU102;
    filp->private_data = ctx;
    return 0;
}

static void opennpu_vma_open(struct vm_area_struct *vma)
{
    struct opennpu_file_ctx *ctx = vma->vm_private_data;
    if (ctx)
        atomic_inc(&ctx->active_mmaps);
}

static void opennpu_vma_close(struct vm_area_struct *vma)
{
    struct opennpu_file_ctx *ctx = vma->vm_private_data;
    if (ctx)
        atomic_dec(&ctx->active_mmaps);
}

static const struct vm_operations_struct opennpu_vm_ops = {
    .open  = opennpu_vma_open,
    .close = opennpu_vma_close,
};

static int opennpu_release(struct inode *inode, struct file *filp)
{
    struct opennpu_file_ctx *ctx = filp->private_data;
    (void)inode;

    if (ctx) {
        bool keep_quarantined = false;
        /* Lock order: opennpu_alloc_global_lock -> ctx->lock -> opennpu_owned_lock */
        mutex_lock(&opennpu_alloc_global_lock);
        mutex_lock(&ctx->lock);
        if ((ctx->alloc_pending || ctx->dma_active || atomic_read(&ctx->active_mmaps) != 0) &&
            ctx->count > 0) {
            keep_quarantined = true;
        } else {
            opennpu_free_all_locked(opennpu_miscdev.this_device, ctx);
        }
        mutex_unlock(&ctx->lock);
        mutex_unlock(&opennpu_alloc_global_lock);
        filp->private_data = NULL;
        if (keep_quarantined) {
            /* Driver-enforced DMA lifetime protection: retain until module unload/reset */
            mutex_lock(&opennpu_quarantine_lock);
            list_add_tail(&ctx->quarantine_node, &opennpu_quarantined_list);
            mutex_unlock(&opennpu_quarantine_lock);
            pr_warn("opennpu_mem: quarantined %u active DMA slot(s) until module unload/reset\n",
                    ctx->count);
        } else {
            mutex_destroy(&ctx->lock);
            kfree(ctx);
        }
    }
    return 0;
}

static int opennpu_mmap(struct file *filp, struct vm_area_struct *vma)
{
    struct opennpu_file_ctx *ctx = filp->private_data;
    struct device *dev = opennpu_miscdev.this_device;
    unsigned long size = vma->vm_end - vma->vm_start;
    unsigned long seg_pages = (unsigned long)OPENNPU_SEG_PAGES;
    unsigned long slot_idx_ul;
    struct opennpu_slot_rec *s;
    const struct vm_operations_struct *orig_ops;
    u32 slot_idx;
    int rc;

    if (!ctx || size == 0 || size > OPENNPU_SEG_SIZE)
        return -EINVAL;
    if ((vma->vm_pgoff % seg_pages) != 0UL)
        return -EINVAL;

    slot_idx_ul = vma->vm_pgoff / seg_pages;
    if (slot_idx_ul >= (unsigned long)OPENNPU_MAX_SLOTS)
        return -EINVAL;
    slot_idx = (u32)slot_idx_ul;

    mutex_lock(&ctx->lock);
    if (ctx->alloc_pending) {
        mutex_unlock(&ctx->lock);
        return -EBUSY;
    }
    if (slot_idx >= ctx->count) {
        mutex_unlock(&ctx->lock);
        return -EINVAL;
    }
    s = &ctx->slots[slot_idx];
    /*
     * Snapshot incoming vm_ops before mapping: Linux 5.15 initializes vma->vm_ops
     * to &dummy_vm_ops (non-NULL), so checking vma->vm_ops != NULL would trigger
     * a false WARN_ON and panic under panic_on_warn=1. Comparing against orig_ops
     * detects only actual backend vm_ops installation without false positives.
     */
    orig_ops = vma->vm_ops;
    if (s->method == OPENNPU_METHOD_DMA_CMA) {
        /* Coherent CMA: use dma_mmap_attrs with aligned slice offset */
        vma->vm_pgoff = (unsigned long)(s->cma_offset >> PAGE_SHIFT);
        rc = dma_mmap_attrs(dev, vma, s->cma_cpu, s->cma_dma_raw, s->cma_size, 0);
    } else {
        /* Streaming page/contig-range: cacheable normal mapping + explicit IOC_SYNC */
        unsigned long pfn = (unsigned long)(s->phys_addr >> PAGE_SHIFT);
        rc = remap_pfn_range(vma, vma->vm_start, pfn, size, vma->vm_page_prot);
    }
    if (rc == 0) {
        if (vma->vm_ops != orig_ops) {
            pr_err_once("opennpu_mem: unexpected backend vm_ops override in mmap\n");
            rc = -EOPNOTSUPP;
        } else {
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 3, 0)
            vm_flags_set(vma, VM_DONTCOPY);
#else
            vma->vm_flags |= VM_DONTCOPY;
#endif
            vma->vm_private_data = ctx;
            vma->vm_ops = &opennpu_vm_ops;
            atomic_inc(&ctx->active_mmaps);
        }
    }
    mutex_unlock(&ctx->lock);
    return rc;
}

static long opennpu_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
    struct opennpu_file_ctx *ctx = filp->private_data;
    struct device *dev = opennpu_miscdev.this_device;
    long rc = 0;

    if (!ctx)
        return -EINVAL;

    switch (cmd) {
    case OPENNPU_MEM_IOC_ALLOC: {
        struct opennpu_alloc_req req;
        u64 high_cursor = OPENNPU_HIGH_DDR_BASE;
        u64 low_cursor  = 0x10000000ULL; /* Skip kernel low-256 MiB */
        u32 i;

        if (copy_from_user(&req, (void __user *)arg, sizeof(req)))
            return -EFAULT;
        if (req.num_slots == 0 || req.num_slots > OPENNPU_MAX_SLOTS ||
            req.ro_slots > req.num_slots || req.flags != 0)
            return -EINVAL;
        if (req.pa_w == 0)
            req.pa_w = OPENNPU_PA_W_ZCU102;
        if (req.pa_w < 32U || req.pa_w > 48U)
            return -EINVAL;

        mutex_lock(&opennpu_alloc_global_lock);
        mutex_lock(&ctx->lock);
        if (ctx->count != 0 || ctx->alloc_pending) {
            mutex_unlock(&ctx->lock);
            mutex_unlock(&opennpu_alloc_global_lock);
            return -EBUSY;
        }

        /* 3-pool allocation order: High DDR -> Order-12 Buddy -> Low Non-CMA -> Low CMA */
        for (i = 0; i < req.num_slots; ++i) {
            struct opennpu_slot_rec *s = &ctx->slots[i];
            int arc;

            /* Enforce >= 512 MiB OS safety watermark before every additional 16 MiB slot */
            if (!opennpu_os_headroom_ok(OPENNPU_SEG_PAGES))
                break;

            arc = opennpu_try_alloc_contig_scan(dev, OPENNPU_HIGH_DDR_BASE, OPENNPU_HIGH_DDR_END,
                                             req.pa_w, OPENNPU_POOL_HIGH_DDR, &high_cursor, s);
            if (arc == -EDQUOT)
                break;
            if (arc != 0) {
                if (!opennpu_os_headroom_ok(OPENNPU_SEG_PAGES))
                    break;
                arc = opennpu_try_alloc_order12(dev, req.pa_w, s);
            }
            if (arc != 0) {
                arc = opennpu_try_alloc_contig_scan(dev, 0x10000000ULL, 0x80000000ULL,
                                                 req.pa_w, OPENNPU_POOL_LOW_PAGE, &low_cursor, s);
                if (arc == -EDQUOT)
                    break;
            }
            if (arc != 0) {
                if (!opennpu_os_headroom_ok(OPENNPU_SEG_PAGES))
                    break;
                arc = opennpu_try_alloc_cma(dev, req.pa_w, s);
            }
            if (arc != 0)
                break;

            if (i < req.ro_slots)
                s->flags |= OPENNPU_SLOT_FLAG_RO;
            opennpu_owned_set(s->phys_addr);
            ctx->count++;
        }

        req.allocated_slots = ctx->count;
        if (req.allocated_slots == 0) {
            mutex_unlock(&ctx->lock);
            mutex_unlock(&opennpu_alloc_global_lock);
            return -ENOMEM;
        }
        ctx->pa_w = req.pa_w;
        /*
         * Mark allocation pending and release locks BEFORE copy_to_user() to
         * prevent lockdep AB-BA deadlock with opennpu_mmap() (mmap_lock -> ctx->lock)
         * while blocking concurrent shared-FD FREE/ALLOC/mmap races until commit.
         */
        ctx->alloc_pending = true;
        mutex_unlock(&ctx->lock);
        mutex_unlock(&opennpu_alloc_global_lock);

        {
            bool copy_err = (copy_to_user((void __user *)arg, &req, sizeof(req)) != 0);

            mutex_lock(&opennpu_alloc_global_lock);
            mutex_lock(&ctx->lock);
            ctx->alloc_pending = false;
            if (copy_err && !ctx->dma_active && atomic_read(&ctx->active_mmaps) == 0) {
                opennpu_free_all_locked(dev, ctx);
                ctx->pa_w = OPENNPU_PA_W_ZCU102;
            }
            mutex_unlock(&ctx->lock);
            mutex_unlock(&opennpu_alloc_global_lock);
            return copy_err ? -EFAULT : 0;
        }
    }

    case OPENNPU_MEM_IOC_GET_SLOTS: {
        struct opennpu_slot_table *tbl;
        u32 i;

        tbl = kzalloc(sizeof(*tbl), GFP_KERNEL);
        if (!tbl)
            return -ENOMEM;

        mutex_lock(&ctx->lock);
        if (ctx->alloc_pending) {
            mutex_unlock(&ctx->lock);
            kfree(tbl);
            return -EBUSY;
        }
        tbl->count = ctx->count;
        tbl->pa_w  = ctx->pa_w;
        for (i = 0; i < ctx->count; ++i) {
            u32 entry = 0;
            struct opennpu_slot_rec *s = &ctx->slots[i];
            if (opennpu_encode_mmu_entry(s->phys_addr,
                                         (s->flags & OPENNPU_SLOT_FLAG_RO) != 0,
                                         ctx->pa_w, &entry) != 0) {
                mutex_unlock(&ctx->lock);
                kfree(tbl);
                return -EIO;
            }
            tbl->slots[i].phys_addr = s->phys_addr;
            tbl->slots[i].dma_addr  = (u64)s->dma_addr;
            tbl->slots[i].slot_idx  = i;
            tbl->slots[i].pool_kind = s->pool_kind;
            tbl->slots[i].flags     = s->flags;
            tbl->slots[i].mmu_entry = entry;
        }
        mutex_unlock(&ctx->lock);

        if (copy_to_user((void __user *)arg, tbl, sizeof(*tbl)))
            rc = -EFAULT;
        kfree(tbl);
        return rc;
    }

    case OPENNPU_MEM_IOC_SYNC: {
        struct opennpu_sync_req req;
        struct opennpu_slot_rec *s;

        if (copy_from_user(&req, (void __user *)arg, sizeof(req)))
            return -EFAULT;
        if (req.size == 0 || (u64)req.offset + (u64)req.size > OPENNPU_SEG_SIZE)
            return -EINVAL;
        if (req.dir != OPENNPU_SYNC_TO_DEVICE && req.dir != OPENNPU_SYNC_TO_CPU)
            return -EINVAL;

        mutex_lock(&ctx->lock);
        if (ctx->alloc_pending) {
            mutex_unlock(&ctx->lock);
            return -EBUSY;
        }
        if (req.slot_idx >= ctx->count) {
            mutex_unlock(&ctx->lock);
            return -EINVAL;
        }
        s = &ctx->slots[req.slot_idx];
        if (s->method == OPENNPU_METHOD_DMA_CMA) {
            /* Coherent CMA mapping: barrier only, never streaming dma_sync_single */
            mb();
        } else if (s->dma_mapped) {
            /* Streaming mapping: preserve DMA_BIDIRECTIONAL matching dma_map_page_attrs */
            if (req.dir == OPENNPU_SYNC_TO_DEVICE) {
                dma_sync_single_for_device(dev, s->dma_addr + req.offset, req.size,
                                           DMA_BIDIRECTIONAL);
            } else {
                dma_sync_single_for_cpu(dev, s->dma_addr + req.offset, req.size,
                                        DMA_BIDIRECTIONAL);
            }
        }
        mutex_unlock(&ctx->lock);
        return 0;
    }

    case OPENNPU_MEM_IOC_FREE:
        /* Serialize free-and-clear with cross-FD allocations: global -> ctx -> owned */
        mutex_lock(&opennpu_alloc_global_lock);
        mutex_lock(&ctx->lock);
        if (ctx->alloc_pending || ctx->dma_active || atomic_read(&ctx->active_mmaps) != 0) {
            mutex_unlock(&ctx->lock);
            mutex_unlock(&opennpu_alloc_global_lock);
            return -EBUSY;
        }
        opennpu_free_all_locked(dev, ctx);
        ctx->pa_w = OPENNPU_PA_W_ZCU102;
        mutex_unlock(&ctx->lock);
        mutex_unlock(&opennpu_alloc_global_lock);
        return 0;

    case OPENNPU_MEM_IOC_DMA_BEGIN:
        mutex_lock(&ctx->lock);
        if (ctx->alloc_pending) {
            mutex_unlock(&ctx->lock);
            return -EBUSY;
        }
        if (ctx->count == 0) {
            mutex_unlock(&ctx->lock);
            return -EINVAL;
        }
        ctx->dma_active = true;
        mutex_unlock(&ctx->lock);
        return 0;

    case OPENNPU_MEM_IOC_DMA_END:
        mutex_lock(&ctx->lock);
        if (ctx->alloc_pending) {
            mutex_unlock(&ctx->lock);
            return -EBUSY;
        }
        ctx->dma_active = false;
        mutex_unlock(&ctx->lock);
        return 0;

    default:
        return -ENOTTY;
    }
}

static const struct file_operations opennpu_fops = {
    .owner          = THIS_MODULE,
    .open           = opennpu_open,
    .release        = opennpu_release,
    .mmap           = opennpu_mmap,
    .unlocked_ioctl = opennpu_ioctl,
};

static struct miscdevice opennpu_miscdev = {
    .minor = MISC_DYNAMIC_MINOR,
    .name  = OPENNPU_DEV_NAME,
    .fops  = &opennpu_fops,
    .mode  = 0660,
};

static int __init opennpu_mem_init(void)
{
    struct device *dev;
    int rc = misc_register(&opennpu_miscdev);
    if (rc != 0)
        return rc;

    dev = opennpu_miscdev.this_device;
    /* Initialize miscdevice dma_mask pointer before configuring 40-bit DMA mask */
    dev->dma_mask = &opennpu_dmamask;
    dev->coherent_dma_mask = DMA_BIT_MASK(40);
    rc = dma_set_mask_and_coherent(dev, DMA_BIT_MASK(40));
    if (rc != 0) {
        misc_deregister(&opennpu_miscdev);
        return rc;
    }

    pr_info("opennpu_mem: registered /dev/%s (40-bit direct DMA, 16 MiB 3-pool allocator)\n",
            OPENNPU_DEV_NAME);
    return 0;
}

static void __exit opennpu_mem_exit(void)
{
    struct opennpu_file_ctx *ctx, *tmp;
    struct device *dev = opennpu_miscdev.this_device;

    mutex_lock(&opennpu_quarantine_lock);
    mutex_lock(&opennpu_alloc_global_lock);
    list_for_each_entry_safe(ctx, tmp, &opennpu_quarantined_list, quarantine_node) {
        list_del(&ctx->quarantine_node);
        mutex_lock(&ctx->lock);
        opennpu_free_all_locked(dev, ctx);
        mutex_unlock(&ctx->lock);
        mutex_destroy(&ctx->lock);
        kfree(ctx);
    }
    mutex_unlock(&opennpu_alloc_global_lock);
    mutex_unlock(&opennpu_quarantine_lock);

    misc_deregister(&opennpu_miscdev);
    pr_info("opennpu_mem: unregistered /dev/%s\n", OPENNPU_DEV_NAME);
}

module_init(opennpu_mem_init);
module_exit(opennpu_mem_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("VIPLAB (Fudan University) and StarSilicon");
MODULE_DESCRIPTION("3-pool 16 MiB-aligned physical segment allocator for ZCU102/VU13P OpenNPU MMU");
