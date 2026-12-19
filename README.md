# SPARK: SystemVerilog Processor Architecture for RISC-V Kernel-boot

SPARK is a 32-bit RISC-V (`RV32I` + `Zicsr`) processor core and multi-master System-on-Chip (SoC) implemented from scratch in SystemVerilog. On the **`arch/sim-computer`** branch, SPARK implements a complete simulated computer architecture with a **4-master AXI4 crossbar**, **32 KB 4-way write-back L2 cache**, **cycle-accurate 4-bank DDR DRAM timing model**, **coherent near-memory PIM accelerator**, **VirtIO-blk-Lite DMA storage backing a real xv6 filesystem**, **asynchronous 2D command-queue GPU blitter**, and **memory-mapped hardware performance counters**.

---

## 1. Branch Topology

| Branch | Base / Tag | Purpose |
| :--- | :--- | :--- |
| `main` | `stage-a/verified` (`d3f1f2c`) | Synthesizable Stage A baseline (Vivado 2019.2 BRAM/LUTRAM, Sv32, L1, PIM, 30/30 `xsim`) |
| `fpga/nexys-a7-100t` | `stage-a/verified` (`d3f1f2c`) | Artix-7 Nexys A7-100T FPGA implementation track |
| **`arch/sim-computer`** | `stage-b2/verified` (`7becd33`) + Polish | Full simulated computer (4M×2S AXI4, L2, banked DRAM, DMA storage, 2D GPU, real xv6 FS) |

---

## 2. 4-Master System Architecture (`arch/sim-computer`)

```text
+-----------------------------------+      +--------------------------------+
|  SPARK RV32I 5-Stage Core         |      |  Near-Memory PIM Accelerator   |
|  - M/S-mode Traps + CLINT/PLIC    |      |  - 6x custom-1 (0b0101011) ops |
|  - Sv32 MMU + TLB                 |      |  - 8-lane SIMD ALU / MAC       |
|  - 4 KB L1I + 4 KB 4-Way WB L1D   |      |  - L1D+L2 CLEAN_INV coherence  |
+-----------------+-----------------+      +---------------+----------------+
                  | AXI4 M0                                | Direct 256-bit
                  |                                        | Row Port
+-----------------+----------------------------------------+----------------+
|        4-Master x 2-Slave AXI4 Crossbar (axi4_xbar.sv, round-robin)       |
|   M0: CPU L1/PTW   M1: Tie-off   M2: Storage DMA   M3: 2D GPU Blitter     |
+--------+------------------------------------------------------+-----------+
         | S0 (0x8000_0000 - 0x8FFF_FFFF)                       | S1 (MMIO)
         v                                                      v
+----------------------------------------+      +---------------------------+
|  32 KB 4-Way Write-Back L2 Cache       |      |  axi4_to_lite.sv Bridge   |
|  (l2_cache.sv, range CLEAN_INV port)   |      |  -> bus_interconnect.sv   |
+-------------------+--------------------+      +-------------+-------------+
                    | AXI4                                    |
                    v                                         v
+----------------------------------------+      +---------------------------+
|  4-Bank Open-Page DDR DRAM Controller  |      |  UART (0x1000_0000)       |
|  (dram_ctrl_model.sv: tRCD/tCAS/tRP/   |      |  CLINT (0x2000_0000)      |
|   tRFC refresh + wide PIM row port)    |      |  PIM MMIO (0x3000_0000)   |
+----------------------------------------+      |  RAMDisk (0x4000_0000)    |
         ^                  ^                   |  Perf Cnt (0x5000_0000)   |
         | M2 AXI4          | M3 AXI4           |  Blk DMA (0x6000_0000)    |
+--------+--------+  +------+-----------+       |  2D GPU  (0x7000_0000)    |
| VirtIO-blk-Lite |  | 2D Command-Queue |       |  PLIC(5) (0xC000_0000)    |
| DMA Storage     |  | GPU Blitter      |       |  VGA FB  (0xF000_0000)    |
| (512 x 512 B)   |  | (FILL/LINE/BLIT/ |       +---------------------------+
|                 |  |  SWAP_BUFFERS)   |
+-----------------+  +------------------+
```

### Memory Map

| Address Range | Active Size | Device / Subsystem | Access |
| :--- | :--- | :--- | :--- |
| `0x0000_0000 - 0x0000_1FFF` | 8 KB | Boot ROM (`instr_mem.sv`, `MEM_DEPTH=2048`) | R/X |
| `0x1000_0000 - 0x1000_00FF` | 256 B | 16550 UART + Mouse MMIO (`uart.sv`) | R/W (uncached) |
| `0x2000_0000 - 0x2000_FFFF` | 64 KB | CLINT (`mtime`, `mtimecmp`, `clint.sv`) | R/W (uncached) |
| `0x3000_0000 - 0x3000_FFFF` | 64 KB | PIM Control & Scratchpad (`pim_top.sv`) | R/W (uncached) |
| `0x4000_0000 - 0x4003_FFFF` | 256 KB | Legacy MMIO RAMDisk (`ramdisk.sv`) | R/W (uncached) |
| `0x5000_0000 - 0x5000_0048` | 76 B | Hardware Performance Counters (`perf_counters.sv`) | R/W (uncached) |
| `0x6000_0000 - 0x6000_0017` | 24 B | VirtIO-blk-Lite DMA Controller (`blk_dma_ctrl.sv`, AXI4 M2) | R/W (uncached) |
| `0x7000_0000 - 0x7000_001F` | 32 B | 2D Command-Queue GPU Blitter (`gpu_2d_top.sv`, AXI4 M3) | R/W (uncached) |
| `0x8000_0000 - 0x8003_FFFF` | 256 KB | Main DRAM via L1 -> L2 -> `dram_ctrl_model.sv` | R/W/X (cached) |
| `0xC000_0000 - 0xC020_0004` | 2 MB | PLIC (`NUM_SOURCES=5`, `plic.sv`) | R/W (uncached) |
| `0xF000_0000 - 0xF004_AFFF` | 300 KB | VGA Framebuffer (`vga_ctrl.sv`, 320×240 RGB444) | R/W (uncached) |

### PLIC Interrupt Map (`NUM_SOURCES = 5`)

| PLIC Source ID | Signal | Peripheral |
| :--- | :--- | :--- |
| `IRQ 1` | `uart_irq` | 16550 UART RX/TX |
| `IRQ 2` | `blk_dma_irq` | VirtIO-blk-Lite DMA Transfer Complete |
| `IRQ 3` | `gpu_done_irq` | 2D GPU Command Queue / `SWAP_BUFFERS` Complete |
| `IRQ 4` | `pim_irq` | Processing-In-Memory Kernel Complete |

---

## 3. Verified Performance Benchmarks (`05_full_benchmarks_verified.log`)

### 3.1 Symmetrical 12-Row Memory-Wall Matrix (CPU vs. Coherent Near-Memory PIM)

| Kernel | Cycles | Instret | IPC | L1D Hit/Miss | L2 Hit/Miss/WB | DRAM R-Hit/Miss/Conf | AXI Beats | PIM Cyc | Match |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :---: |
| `4KB  VADD Cold DRAM CPU` | 47,445 | 10,254 | 0.22 | 3076 / 385 | 3236 / 388 / 0 | 0 / 63 / 326 | 3,112 | 0 | PASS |
| `4KB  VADD Warm L1+L2 CPU` | 35,736 | 10,254 | 0.29 | 3076 / 385 | 4132 / 4 / 0 | 0 / 3 / 2 | 40 | 0 | PASS |
| `4KB  VADD Near-Memory PIM` | 2,554 | 15 | 0.01 | 4 / 1 | 21 / 3 / 0 | 0 / 1 / 3 | 32 | 2,466 | PASS |
| `16KB VADD Cold DRAM CPU` | 203,813 | 40,974 | 0.20 | 12292 / 1537 | 14365 / 1539 / 137 | 0 / 275 / 1403 | 13,424 | 0 | PASS |
| `16KB VADD Warm L1+L2 CPU` | 186,134 | 40,974 | 0.22 | 12292 / 1537 | 15402 / 1022 / 250 | 240 / 250 / 784 | 10,192 | 0 | PASS |
| `16KB VADD Near-Memory PIM` | 6,368 | 15 | 0.00 | 4 / 1 | 14 / 2 / 0 | 1 / 1 / 1 | 24 | 6,351 | PASS |
| `4KB  VMAC Cold DRAM CPU` | 48,277 | 23,567 | 0.49 | 2052 / 257 | 1827 / 261 / 0 | 1 / 67 / 194 | 2,096 | 0 | PASS |
| `4KB  VMAC Warm L1+L2 CPU` | 38,700 | 23,567 | 0.61 | 2052 / 257 | 2099 / 5 / 0 | 3 / 3 / 0 | 48 | 0 | PASS |
| `4KB  VMAC Near-Memory PIM` | 2,159 | 17 | 0.01 | 4 / 1 | 21 / 3 / 0 | 1 / 3 / 0 | 32 | 2,069 | PASS |
| `16KB VMAC Cold DRAM CPU` | 192,229 | 94,223 | 0.49 | 8196 / 1025 | 7196 / 1028 / 0 | 2 / 259 / 768 | 8,232 | 0 | PASS |
| `16KB VMAC Warm L1+L2 CPU` | 154,810 | 94,223 | 0.61 | 8196 / 1025 | 8215 / 33 / 0 | 8 / 13 / 13 | 272 | 0 | PASS |
| `16KB VMAC Near-Memory PIM` | 4,891 | 17 | 0.00 | 4 / 1 | 14 / 2 / 0 | 0 / 3 / 0 | 24 | 4,801 | PASS |

- **Speedups:** `4KB VADD` `18.58x` (cold) / `13.99x` (warm) | `16KB VADD` `32.01x` (cold) / `29.23x` (warm) | `4KB VMAC` `22.36x` (cold) / `17.92x` (warm) | `16KB VMAC` `39.30x` (cold) / `31.65x` (warm).

### 3.2 2D GPU Command-Queue Offload & 8 KB Storage DMA

| Workload | Metric | Measured Result |
| :--- | :--- | :--- |
| **320×240 Scene** (clear + 4 rects + 2 lines + 32×32 blit) | CPU SW Render / AXI Beats | `2,028,272` cycles / `108,968` beats |
| | GPU Submit (CPU) / Total Wall / Active / AXI Beats | `2,075` / `651,782` / `649,967` cycles / `114,976` beats |
| | Speedup / Pixel Match (`0xa65c3013`) | **`977.48x` offload**, **`3.11x` wall**, **0/76,800 diffs** |
| **8 KB Storage DMA** (16 sectors, LBA 1..16) | Wall / Active / Sectors / AXI Beats | `9,786` / `9,504` cycles / **`16` sectors** / `32` beats |
| | Throughput / Byte Match vs `fs.hex` | **`0.84 B/cycle`**, **`0x10203040`**, **0/8,192 diffs** |

---

## 4. Verification & Getting Started

SPARK is verified with **Xilinx Vivado 2019.2 (`xvlog`/`xelab`/`xsim`)** and **Verilator 5.020**:

- **Strict Verilator Lint:** `LINT_EXIT=0` using only `-Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM` across the explicit 44-file `spark_soc_top` RTL list.
- **Vivado 2019.2 `xsim`:** **35/35** unit & system testbenches PASS (`tb_alu` .. `tb_spark_xv6_boot`, including `tb_axi4_xbar`, `tb_l2_cache`, `tb_dram_ctrl_model`, `tb_blk_dma_ctrl`, `tb_gpu_2d`).
- **Architectural & Coherence Harnesses:** Phase 3 Torture **28/28 PASS** (`scause=13` Sv32 load page fault), Phase 5 PIM Coherence **8/8 PASS** (direct `main_ram` execution without MMIO copy).
- **xv6 Real FS + DMA Boot:** `satp=0x8008003f`, `blk_dma xfers=1`, `76800/76800` VRAM pixels, and `scripts/spark_interactive.py --headless --test` **7/7 PASS** (including real on-disk `ls` and `cat README` via AXI4 DMA).

### Quick Reproduction Commands

```bash
# 1. Build xv6 kernel + fs.hex images
make -C sw/xv6 clean all

# 2. Build Verilator SoC simulator and run interactive bridge tests (7/7)
make -C sim -j2
python3 scripts/spark_interactive.py --headless --test

# 3. Strict Verilator lint (no warning-suppression creep)
verilator --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDPARAM \
  -Irtl/pkg -Irtl/bus --top-module spark_soc_top \
  rtl/pkg/riscv_pkg.sv rtl/bus/axi4_pkg.sv \
  rtl/core/alu.sv rtl/core/reg_file.sv rtl/core/imm_gen.sv rtl/core/ctrl_unit.sv \
  rtl/core/alu_ctrl.sv rtl/core/branch_unit.sv rtl/core/pc_reg.sv rtl/core/instr_mem.sv \
  rtl/core/data_mem.sv rtl/core/if_id_reg.sv rtl/core/id_ex_reg.sv rtl/core/ex_mem_reg.sv \
  rtl/core/mem_wb_reg.sv rtl/core/forwarding_unit.sv rtl/core/hazard_unit.sv rtl/core/csr_file.sv \
  rtl/core/trap_ctrl.sv rtl/core/tlb.sv rtl/core/mmu_sv32.sv rtl/core/icache.sv \
  rtl/core/dcache.sv rtl/core/cpu_pipe.sv rtl/core/custom_decoder.sv \
  rtl/periph/uart.sv rtl/periph/clint.sv rtl/periph/plic.sv rtl/periph/ramdisk.sv \
  rtl/periph/vga_ctrl.sv rtl/periph/perf_counters.sv rtl/periph/bus_interconnect.sv \
  rtl/bus/axi4_xbar.sv rtl/bus/axi4_to_lite.sv \
  rtl/mem_subsys/l2_cache.sv rtl/mem_subsys/dram_ctrl_model.sv \
  rtl/storage/blk_dma_ctrl.sv rtl/gpu/gpu_2d_top.sv \
  rtl/pim/pim_buffer.sv rtl/pim/pim_simd_alu.sv rtl/pim/pim_ctrl.sv rtl/pim/pim_top.sv \
  rtl/top/spark_soc_top.sv
```

---

## 5. Repository Structure

```text
SPARK/
├── rtl/
│   ├── bus/         # axi4_pkg.sv, axi4_xbar.sv (4M×2S), axi4_to_lite.sv
│   ├── core/        # cpu_pipe.sv, mmu_sv32.sv, tlb.sv, icache.sv, dcache.sv, csr_file.sv, trap_ctrl.sv
│   ├── gpu/         # gpu_2d_top.sv (16B cmd ring, FILL_RECT/DRAW_LINE/BLIT_RECT/SWAP_BUFFERS)
│   ├── mem_subsys/  # l2_cache.sv (32 KB 4-way WB), dram_ctrl_model.sv (4-bank DDR timing)
│   ├── periph/      # uart.sv, clint.sv, plic.sv, ramdisk.sv, vga_ctrl.sv, perf_counters.sv, bus_interconnect.sv
│   ├── pim/         # pim_top.sv, pim_ctrl.sv, pim_simd_alu.sv, pim_buffer.sv
│   ├── storage/     # blk_dma_ctrl.sv (VirtIO-blk-Lite DMA, 512×512 B)
│   └── top/         # spark_soc_top.sv (4-master SoC integration), soc_top.sv
├── tb/              # 35 self-checking unit & system testbenches
├── sim/             # Verilator Makefile + Tcl/DO scripts
├── sw/              # BootROM, xv6 RV32I/Sv32 port (DMA-backed fs.c/ramdisk.c/sh.c/gui_apps.c)
└── scripts/         # spark_interactive.py (TCP/UART/Mouse bridge + 7-test suite)
```
