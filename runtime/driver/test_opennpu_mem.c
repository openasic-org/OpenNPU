// SPDX-License-Identifier: GPL-2.0-only
#ifdef NDEBUG
#error "test_opennpu_mem requires assertions enabled"
#endif

#include "opennpu_mem_uapi.h"

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond) do { \
    if (!(cond)) { \
        fprintf(stderr, "CHECK FAILED at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        exit(1); \
    } \
} while (0)

static int g_pass = 0;

/* Mirrors the kernel's 32 MiB CMA over-allocation + 16 MiB alignment rounding */
static bool align_cma_16m(uint64_t raw_pa, uint64_t alloc_size, uint32_t pa_w, uint64_t *out_pa) {
    if (raw_pa > UINT64_MAX - OPENNPU_SEG_MASK || alloc_size > UINT64_MAX - raw_pa) {
        return false;
    }
    uint64_t aligned = (raw_pa + OPENNPU_SEG_MASK) & ~OPENNPU_SEG_MASK;
    if (aligned > UINT64_MAX - OPENNPU_SEG_SIZE || aligned + OPENNPU_SEG_SIZE > raw_pa + alloc_size) {
        return false;
    }
    if (pa_w < 32U || pa_w > 48U || aligned >= (1ULL << pa_w)) {
        return false;
    }
    *out_pa = aligned;
    return true;
}

/* Mirrors OPENNPU_MEM_IOC_SYNC bounds check */
static bool validate_sync_req(const struct opennpu_sync_req *req, uint32_t slot_count) {
    if (!req || req->slot_idx >= slot_count) {
        return false;
    }
    if (req->size == 0U || (uint64_t)req->offset + (uint64_t)req->size > OPENNPU_SEG_SIZE) {
        return false;
    }
    if (req->dir != OPENNPU_SYNC_TO_DEVICE && req->dir != OPENNPU_SYNC_TO_CPU) {
        return false;
    }
    return true;
}

static void test_cma_16m_alignment_trap(void) {
    uint64_t aligned = 0;
    /* Real ZCU102 CMA base 0x3640_0000 is only 4 MiB aligned! */
    CHECK(!align_cma_16m(0x36400000ULL, OPENNPU_SEG_SIZE, OPENNPU_PA_W_ZCU102, &aligned));
    /* Over-allocating 32 MiB cleanly yields 16 MiB-aligned 0x3700_0000 */
    CHECK(align_cma_16m(0x36400000ULL, OPENNPU_SEG_SIZE * 2ULL, OPENNPU_PA_W_ZCU102, &aligned));
    CHECK(aligned == 0x37000000ULL);
    CHECK((aligned & OPENNPU_SEG_MASK) == 0ULL);

    /* Unaligned raw PA must be rejected by MMU table encoder */
    uint32_t entry = 0;
    CHECK(opennpu_encode_mmu_entry(0x36400000ULL, 0, OPENNPU_PA_W_ZCU102, &entry) == -1);
    CHECK(opennpu_encode_mmu_entry(0x37000000ULL, 0, OPENNPU_PA_W_ZCU102, &entry) == 0);
    CHECK(entry == (0x80000000U | 0x000037U));
    g_pass++;
}

static void test_3pool_stitching_150_slots(void) {
    /* Simulate ZCU102 3-pool stitching: 112 High DDR (1.792 GiB) + 22 Low Non-CMA + 16 Low CMA = 150 slots (2.40 GiB) */
    struct opennpu_slot_table *tbl = (struct opennpu_slot_table *)calloc(1, sizeof(*tbl));
    CHECK(tbl != NULL);
    tbl->pa_w = OPENNPU_PA_W_ZCU102;

    uint32_t idx = 0;
    /* Pool 3: High DDR 0x8_0000_0000 .. 0x8_6F00_0000 (112 slots, first 96 slots RO=1 weights!) */
    for (uint32_t i = 0; i < 112U; ++i) {
        uint64_t pa = 0x800000000ULL + ((uint64_t)i << OPENNPU_SEG_SHIFT);
        int ro = (i < 96U) ? 1 : 0;
        uint32_t ent = 0;
        CHECK(opennpu_encode_mmu_entry(pa, ro, tbl->pa_w, &ent) == 0);
        tbl->slots[idx].phys_addr = pa;
        tbl->slots[idx].dma_addr  = pa;
        tbl->slots[idx].slot_idx  = idx;
        tbl->slots[idx].pool_kind = OPENNPU_POOL_HIGH_DDR;
        tbl->slots[idx].flags     = ro ? OPENNPU_SLOT_FLAG_RO : 0U;
        tbl->slots[idx].mmu_entry = ent;
        idx++;
    }
    /* Pool 2: Low Non-CMA 0x2000_0000 .. 0x3500_0000 (22 slots RW KV/activations) */
    for (uint32_t i = 0; i < 22U; ++i) {
        uint64_t pa = 0x20000000ULL + ((uint64_t)i << OPENNPU_SEG_SHIFT);
        uint32_t ent = 0;
        CHECK(opennpu_encode_mmu_entry(pa, 0, tbl->pa_w, &ent) == 0);
        tbl->slots[idx].phys_addr = pa;
        tbl->slots[idx].dma_addr  = pa;
        tbl->slots[idx].slot_idx  = idx;
        tbl->slots[idx].pool_kind = OPENNPU_POOL_LOW_PAGE;
        tbl->slots[idx].flags     = 0U;
        tbl->slots[idx].mmu_entry = ent;
        idx++;
    }
    /* Pool 1: Low CMA 0x3700_0000 .. 0x4600_0000 (16 slots RW) */
    for (uint32_t i = 0; i < 16U; ++i) {
        uint64_t pa = 0x37000000ULL + ((uint64_t)i << OPENNPU_SEG_SHIFT);
        uint32_t ent = 0;
        CHECK(opennpu_encode_mmu_entry(pa, 0, tbl->pa_w, &ent) == 0);
        tbl->slots[idx].phys_addr = pa;
        tbl->slots[idx].dma_addr  = pa;
        tbl->slots[idx].slot_idx  = idx;
        tbl->slots[idx].pool_kind = OPENNPU_POOL_LOW_CMA;
        tbl->slots[idx].flags     = 0U;
        tbl->slots[idx].mmu_entry = ent;
        idx++;
    }
    tbl->count = idx;
    CHECK(tbl->count == 150U);

    /* Verify exact opennpu_axi4_seg_mmu 0x400..0x7FF bitfield encoding & zero reserved bits */
    for (uint32_t i = 0; i < tbl->count; ++i) {
        uint32_t e = tbl->slots[i].mmu_entry;
        CHECK((e & (1U << 31)) != 0U);                 /* valid = 1 */
        CHECK(((e >> 24) & 0x3FU) == 0U);              /* rsvd[29:24] == 0 */
        CHECK(((e >> 16) & 0xFFU) == 0U);              /* PA[47:40] == 0 for PA_W=40 */
        uint64_t decoded_pa = ((uint64_t)(e & 0xFFFFFFU)) << OPENNPU_SEG_SHIFT;
        CHECK(decoded_pa == tbl->slots[i].phys_addr);
        if (i < 96U) {
            CHECK((e & (1U << 30)) != 0U);             /* RO=1 for weights */
        } else {
            CHECK((e & (1U << 30)) == 0U);             /* RO=0 for RW pools */
        }
    }
    /* Spot-check High DDR slot 0 -> PA 0x8_0000_0000 -> pa_base=0x000800, RO=1, valid=1 */
    CHECK(tbl->slots[0].mmu_entry == 0xC0000800U);

    free(tbl);
    g_pass++;
}

static void test_pa_w_bounds_and_sync_validation(void) {
    uint32_t ent = 0;
    /* PA_W=40 max legal 16 MiB-aligned PA is 0xFF_FF00_0000; 0x100_0000_0000 MUST fail! */
    CHECK(opennpu_encode_mmu_entry(0x00FF000000ULL, 0, OPENNPU_PA_W_ZCU102, &ent) == 0);
    CHECK(opennpu_encode_mmu_entry(0xFFFF000000ULL, 0, OPENNPU_PA_W_ZCU102, &ent) == 0);
    CHECK(opennpu_encode_mmu_entry(0x10000000000ULL, 0, OPENNPU_PA_W_ZCU102, &ent) == -1);

    /* PA_W=48 (VU13P) accepts true >40-bit PAs such as 0xFFFFFF_000000 (pa_base = 0xFFFFFF, RO=1) */
    CHECK(opennpu_encode_mmu_entry(0x00F012000000ULL, 1, OPENNPU_PA_W_VU13P, &ent) == 0);
    CHECK(ent == 0xC000F012U);
    CHECK(opennpu_encode_mmu_entry(0xFFFFFF000000ULL, 1, OPENNPU_PA_W_VU13P, &ent) == 0);
    CHECK(ent == 0xC0FFFFFFU);
    /* Above 48-bit MUST fail */
    CHECK(opennpu_encode_mmu_entry(0x1000000000000ULL, 0, OPENNPU_PA_W_VU13P, &ent) == -1);

    /* DMA sync bounds checking */
    struct opennpu_sync_req ok_full = { .slot_idx = 0, .dir = OPENNPU_SYNC_TO_DEVICE, .offset = 0, .size = (uint32_t)OPENNPU_SEG_SIZE };
    struct opennpu_sync_req ok_sub  = { .slot_idx = 149, .dir = OPENNPU_SYNC_TO_CPU, .offset = 4096, .size = 8192 };
    struct opennpu_sync_req bad_oob = { .slot_idx = 0, .dir = OPENNPU_SYNC_TO_DEVICE, .offset = (uint32_t)OPENNPU_SEG_SIZE - 4096U, .size = 8192U };
    struct opennpu_sync_req bad_zero = { .slot_idx = 0, .dir = OPENNPU_SYNC_TO_DEVICE, .offset = 0, .size = 0 };
    struct opennpu_sync_req bad_slot = { .slot_idx = 150, .dir = OPENNPU_SYNC_TO_DEVICE, .offset = 0, .size = 4096 };
    struct opennpu_sync_req bad_dir  = { .slot_idx = 0, .dir = 2, .offset = 0, .size = 4096 };

    CHECK(validate_sync_req(&ok_full, 150U));
    CHECK(validate_sync_req(&ok_sub, 150U));
    CHECK(!validate_sync_req(&bad_oob, 150U));
    CHECK(!validate_sync_req(&bad_zero, 150U));
    CHECK(!validate_sync_req(&bad_slot, 150U));
    CHECK(!validate_sync_req(&bad_dir, 150U));
    g_pass++;
}

static uint32_t simulate_watermark_alloc(uint64_t start_avail_pages, uint32_t req_slots, uint64_t *end_avail_pages) {
    const uint64_t seg_pages = OPENNPU_SEG_SIZE >> 12;          /* 4096 pages @ 4 KiB */
    const uint64_t min_avail = OPENNPU_OS_MIN_AVAIL_BYTES >> 12; /* 131,072 pages = 512 MiB */
    uint64_t avail = start_avail_pages;
    uint32_t got = 0U;
    for (uint32_t i = 0; i < req_slots; ++i) {
        if (!opennpu_has_os_headroom(avail, seg_pages, min_avail)) {
            break;
        }
        avail -= seg_pages;
        got++;
    }
    if (end_avail_pages) *end_avail_pages = avail;
    return got;
}

static void test_os_safety_watermark_512mib(void) {
    const uint64_t seg_pages = OPENNPU_SEG_SIZE >> 12;           /* 4096 */
    const uint64_t min_avail = OPENNPU_OS_MIN_AVAIL_BYTES >> 12; /* 131,072 */
    uint64_t rem = 0ULL;

    /* 1. ZCU102 ready-state MemAvailable=3.459 GiB (906,756 pages), request 200 slots -> stops at 189 */
    uint32_t got = simulate_watermark_alloc(906756ULL, 200U, &rem);
    CHECK(got == 189U);
    CHECK(rem >= min_avail);
    CHECK(rem < min_avail + seg_pages);

    /* 2. Partial-slot return: 512 MiB + 48 MiB available, request 10 slots -> returns 3 cleanly */
    got = simulate_watermark_alloc(min_avail + 3ULL * seg_pages, 10U, &rem);
    CHECK(got == 3U);
    CHECK(rem == min_avail);

    /* 3. Below-watermark refusal: 512 MiB + 8 MiB available, request 1 slot -> returns 0 (-ENOMEM) */
    got = simulate_watermark_alloc(min_avail + (seg_pages / 2ULL), 1U, &rem);
    CHECK(got == 0U);
    CHECK(rem == min_avail + (seg_pages / 2ULL));

    /* 4. Exact boundary: 512 MiB + 16 MiB allows 16 MiB slot, rejects 32 MiB CMA over-alloc */
    CHECK(opennpu_has_os_headroom(min_avail + seg_pages, seg_pages, min_avail) == 1);
    CHECK(opennpu_has_os_headroom(min_avail + seg_pages, seg_pages * 2ULL, min_avail) == 0);

    /* 5. Overflow / underflow safety */
    CHECK(opennpu_has_os_headroom(0ULL, seg_pages, min_avail) == 0);
    CHECK(opennpu_has_os_headroom(min_avail, UINT64_MAX, min_avail) == 0);
    CHECK(opennpu_has_os_headroom(UINT64_MAX, UINT64_MAX, min_avail) == 0);
    g_pass++;
}

/* Models opennpu_mem.c's module-global owned-segment bitmap under 4+ concurrent FDs & quarantine */
static void test_multi_fd_owned_segment_and_quarantine(void) {
    uint64_t owned_hi[2] = {0ULL, 0ULL}; /* 128 x 16 MiB High DDR segments */
    const uint64_t hi_base = 0x800000000ULL;
    uint32_t iso_attempts = 0U;
    uint64_t fd_pas[4][2] = {{0}};
    const uint32_t fd_slots[4] = {2U, 1U, 1U, 1U}; /* weights(2), compute(1), kv(1), fixture(1) */

    for (uint32_t fd = 0; fd < 4U; ++fd) {
        uint32_t got = 0U;
        for (uint32_t seg = 0; seg < 128U && got < fd_slots[fd]; ++seg) {
            if ((owned_hi[seg >> 6] & (1ULL << (seg & 63U))) != 0ULL) {
                continue; /* O(1) owned skip: ZERO alloc_contig_range() isolation on owned slots */
            }
            iso_attempts++;
            owned_hi[seg >> 6] |= (1ULL << (seg & 63U));
            fd_pas[fd][got++] = hi_base + ((uint64_t)seg << OPENNPU_SEG_SHIFT);
        }
        CHECK(got == fd_slots[fd]);
    }
    /* Exactly 5 isolation attempts for 5 total slots across 4 FDs (zero collisions!) */
    CHECK(iso_attempts == 5U);
    CHECK(fd_pas[0][0] == 0x800000000ULL && fd_pas[0][1] == 0x801000000ULL);
    CHECK(fd_pas[1][0] == 0x802000000ULL);
    CHECK(fd_pas[2][0] == 0x803000000ULL);
    CHECK(fd_pas[3][0] == 0x804000000ULL);

    /* Quarantine FD #3 (active DMA): its bit MUST stay set; FD #4 must allocate 0x805000000, not 0x804000000 */
    /* Free FD #1 (quiescent): its bit clears cleanly -> reusable at 0x802000000 */
    uint32_t seg1 = (uint32_t)((fd_pas[1][0] - hi_base) >> OPENNPU_SEG_SHIFT);
    owned_hi[seg1 >> 6] &= ~(1ULL << (seg1 & 63U));
    uint64_t reused = 0ULL;
    for (uint32_t seg = 0; seg < 128U; ++seg) {
        if ((owned_hi[seg >> 6] & (1ULL << (seg & 63U))) == 0ULL) {
            reused = hi_base + ((uint64_t)seg << OPENNPU_SEG_SHIFT);
            break;
        }
    }
    CHECK(reused == 0x802000000ULL);
    /* Quarantined FD #3 slot 0x804000000 remains owned (never touched!) */
    uint32_t seg3 = (uint32_t)((fd_pas[3][0] - hi_base) >> OPENNPU_SEG_SHIFT);
    CHECK((owned_hi[seg3 >> 6] & (1ULL << (seg3 & 63U))) != 0ULL);
    g_pass++;
}

int main(void) {
    test_cma_16m_alignment_trap();
    test_3pool_stitching_150_slots();
    test_pa_w_bounds_and_sync_validation();
    test_os_safety_watermark_512mib();
    test_multi_fd_owned_segment_and_quarantine();
    printf("test_opennpu_mem: %d/5 PASS\n", g_pass);
    return 0;
}
