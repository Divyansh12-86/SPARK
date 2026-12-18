#include "types.h"
#include "param.h"
#include "memlayout.h"
#include "riscv.h"
#include "defs.h"
#include "fs.h"
#include "buf.h"

// VirtIO-blk-Lite DMA Storage Controller MMIO Registers (0x6000_0000)
#define BLK_REG_RING_BASE  ((volatile uint32_t *)(BLK_DMA_BASE + 0x00))
#define BLK_REG_RING_SIZE  ((volatile uint32_t *)(BLK_DMA_BASE + 0x04))
#define BLK_REG_DOORBELL   ((volatile uint32_t *)(BLK_DMA_BASE + 0x08))
#define BLK_REG_STATUS     ((volatile uint32_t *)(BLK_DMA_BASE + 0x0C))
#define BLK_REG_IRQ_ACK    ((volatile uint32_t *)(BLK_DMA_BASE + 0x10))
#define BLK_REG_SEEK_LAT   ((volatile uint32_t *)(BLK_DMA_BASE + 0x14))

// 16-byte DMA descriptor matching rtl/storage/blk_dma_ctrl.sv
struct blk_dma_desc {
    uint32_t lba;
    uint32_t buf_paddr;
    uint32_t flags;   // bit 0: is_write, bits[15:8]: sector_count
    uint32_t status;  // written back by hardware
};

// 32-byte aligned descriptor ring in kernel DRAM
static struct blk_dma_desc dma_ring[4] __attribute__((aligned(32)));
// 32-byte aligned 512B bounce buffer for DMA sector transfers
static uchar dma_bounce[BSIZE] __attribute__((aligned(32)));
static uint32_t dma_tail = 0;

void ramdisk_init(void) {
    dma_tail = 0;
    *BLK_REG_RING_BASE = (uint32_t)dma_ring;
    *BLK_REG_RING_SIZE = 4;
    *BLK_REG_SEEK_LAT  = 20;
    *BLK_REG_IRQ_ACK   = 1;
}

void ramdisk_rw(struct buf *b) {
    if (b->blockno >= FSSIZE)
        panic("ramdisk_rw: blockno out of range");

    int is_write = (b->flags & B_DIRTY) ? 1 : 0;
    uint32_t idx = dma_tail & 3U;

    if (is_write) {
        memmove(dma_bounce, b->data, BSIZE);
    }

    dma_ring[idx].lba       = b->blockno;
    dma_ring[idx].buf_paddr = (uint32_t)dma_bounce;
    dma_ring[idx].flags     = (1U << 8) | (uint32_t)(is_write ? 1 : 0);
    dma_ring[idx].status    = 0xFFFFFFFFU;

    // Advance tail doorbell (triggers automatic L1D flush + AXI4 DMA in hardware)
    dma_tail = (dma_tail + 1U) & 3U;
    *BLK_REG_DOORBELL = dma_tail;

    // Wait for DMA controller to complete and clear busy (bit 0)
    int timeout = 200000;
    while ((*BLK_REG_STATUS & 1U) || (((*BLK_REG_STATUS >> 8) & 0xFFU) != dma_tail)) {
        if (--timeout <= 0)
            panic("ramdisk_rw: blk_dma timeout");
    }

    if (*BLK_REG_STATUS & 4U)
        panic("ramdisk_rw: blk_dma error");

    // Acknowledge completion IRQ
    *BLK_REG_IRQ_ACK = 1;

    if (is_write) {
        b->flags &= ~B_DIRTY;
    } else {
        memmove(b->data, dma_bounce, BSIZE);
    }
    b->valid = 1;
}
