# SPARK — Digilent Nexys A7-100T Hardware Track (`fpga/nexys-a7-100t`)

SPARK is a 32-bit RISC-V (`RV32I` + `Zicsr`) 5-stage pipelined processor core and System-on-Chip (SoC) implemented from scratch in synthesizable SystemVerilog.

On the **`fpga/nexys-a7-100t`** branch, SPARK closes **full Vivado 2019.2 synthesis, place-and-route, static timing analysis, DRC, and compressed bitstream generation (`.bit`)** targeting the **Digilent Nexys A7-100T (`xc7a100tcsg324-1`)**.

---

## 1. Branch Topology

| Branch | Base / Tag | Purpose |
| :--- | :--- | :--- |
| `main` | `stage-a/verified` (`d3f1f2c`) | Synthesizable Stage A baseline (BRAM/LUTRAM, Sv32, L1, PIM, 30/30 `xsim`) |
| **`fpga/nexys-a7-100t`** | `d3f1f2c` + FPGA Track | Nexys A7-100T `MMCME2_BASE`, XDC pinout, 64 KB RAMDisk, closed `.bit` |
| `arch/sim-computer` | `stage-b/complete` (`66c39c2`) | Full simulated computer (4M×2S AXI4, L2, DDR model, DMA storage, 2D GPU) |

---

## 2. Post-Route Utilization (`xc7a100tcsg324-1`)

Source: `report_utilization -hierarchical -hierarchical_depth 2` (`post_route_util.rpt`, Vivado v2019.2)

| Resource | Used | Available | Utilization | Notes |
| :--- | ---: | ---: | ---: | :--- |
| **Total LUTs** | **11,091** | 63,400 | **17.49%** | `8,133` logic + `2,958` LUTRAM |
| **LUTRAM** | **2,958** | 19,000 | **15.57%** | `icache` (746), `dcache` (792), `pim_top` (1,408), `uart` (12) |
| **Flip-Flops (FFs)** | **5,722** | 126,800 | **4.51%** | Pipeline, CSRs, MMU/TLB, caches, peripherals |
| **Block RAM (`RAMB36E1`)** | **116** | 135 | **85.93%** | `main_ram` (64), `vga_ctrl` (36), `ramdisk` 64 KB (16); **19 free** |
| **DSP48E1** | **25** | 240 | **10.42%** | `pim_top` (24), `vga_ctrl` (1) |
| **MMCM (`MMCME2_BASE`)** | **1** | 6 | **16.67%** | 100 MHz → 50.00 MHz `clk_sys` + 25.00 MHz `clk_vga` |
| **User I/O** | **26** | 210 | **12.38%** | All 26 ports placed (`FIXED`, `LVCMOS33`) |

---

## 3. Post-Route Timing, Routing & Bitstream

| Metric | Target | Measured Result | Status |
| :--- | :--- | :--- | :---: |
| **`clk_sys` (50.00 MHz) WNS / Fmax** | `>= 0.000 ns` | **`+0.317 ns`** (`Fmax = 50.81 MHz`, `0/40,737` failing) | **MET** |
| **`clk_sys` WHS / WPWS** | `>= 0.000 ns` | **`+0.041 ns` / `+8.750 ns`** | **MET** |
| **`clk_vga` (25.00 MHz) WNS / WHS** | `>= 0.000 ns` | **`+26.763 ns` / `+0.132 ns`** (`0/714` failing) | **MET** |
| **Design-Wide WPWS** | `>= 0.000 ns` | **`+3.000 ns`** (`0/8,904` failing) | **MET** |
| **Route Status** | `0` unrouted | `15,602 / 15,602` routed nets, **`0` errors** | **PASS** |
| **DRC** | `0` Errors | **`0` Errors** (`50` non-fatal DSP pipelining warnings) | **PASS** |
| **Bitstream (`spark_nexys_a7.bit`)** | Non-empty `.bit` | **`1,909,593` bytes** (compressed) | **PASS** |
| **SHA256** | Verified | `51282ac962fbf8714fec431db6e1ae8b5a5cc7bd7e4021882b753f3e36b7760e` | **PASS** |

---

## 4. Digilent Nexys A7-100T Pinout (`fpga/nexys_a7_100t.xdc`)

All I/O use `IOSTANDARD LVCMOS33`.

| Group | Signal(s) | Package Pin(s) | Notes |
| :--- | :--- | :--- | :--- |
| Clock | `clk_100mhz` | `E3` | 100.000 MHz onboard oscillator |
| Reset | `cpu_resetn` | `C12` | Active-low `CPU_RESETN` pushbutton (2-FF synced) |
| UART | `uart_rx`, `uart_tx` | `C4`, `D4` | FTDI USB-RS232 (`uart_rx` 2-FF synced) |
| VGA Red | `vga_r[0..3]` | `A3`, `B4`, `C5`, `A4` | 12-bit RGB444 resistor ladder |
| VGA Green | `vga_g[0..3]` | `C6`, `A5`, `B6`, `A6` | 12-bit RGB444 resistor ladder |
| VGA Blue | `vga_b[0..3]` | `B7`, `C7`, `D7`, `D8` | 12-bit RGB444 resistor ladder |
| VGA Sync | `vga_hs`, `vga_vs` | `B11`, `B12` | 640×480 @ 60 Hz scanout (25.00 MHz pixel clock) |
| LEDs | `led[0..7]` | `H17`, `K15`, `J13`, `N14`, `R18`, `V17`, `U17`, `U16` | `[0]` MMCM locked, `[1]` heartbeat, `[2]` `satp[31]`, `[3]` S-mode, `[4]` UART TX, `[5]` VSync, `[6]` PIM busy, `[7]` `rst_sys_n` |

---

## 5. Build, Simulate & Program

```bash
# 1. Source Vivado 2019.2
source /mnt/66C62266C62236A9/Xilinx/Vivado/2019.2/settings64.sh

# 2. Build 64 KB FPGA RAMDisk image (if modifying sw/xv6)
python3 sw/xv6/mkfs.py sw/xv6/fs_fpga.img --blocks 128
python3 sw/bin2hex.py sw/xv6/fs_fpga.img sw/xv6/fs_fpga.hex 16384

# 3. Full non-project synthesis, place-and-route, reports, and bitstream
vivado -mode batch -nojournal -source fpga/build_nexys_a7.tcl -tclargs ../spark-audit/fpga_build

# 4. Program Nexys A7-100T over USB-JTAG (Vivado Hardware Manager)
vivado -mode batch -nojournal -source <(cat << 'EOF'
open_hw_manager
connect_hw_server
open_hw_target
set dev [lindex [get_hw_devices xc7a100t*] 0]
set_property PROGRAM.FILE {../spark-audit/fpga_build/spark_nexys_a7.bit} $dev
program_hw_devices $dev
close_hw_manager
EOF
)
```
