// ============================================================================
// File:        spark_soc_top.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Full Unified System-on-Chip (SoC) Integration.
//
//              Unifies:
//                1. 5-Stage Pipelined RV32I Processor Core (cpu_pipe)
//                2. Sv32 Memory Management Unit & TLB (mmu_sv32)
//                3. L1 Instruction Cache (icache) & L1 Data Cache (dcache)
//                4. Custom Instruction Decoder (custom_decoder) with PIM Handshake
//                5. Processing-In-Memory (PIM) Subsystem (pim_top)
//                6. Software-Rendered VGA Controller & Framebuffer (vga_ctrl)
//                7. 16550 UART Serial Controller (uart)
//                8. Core Local Interruptor (clint) & PLIC (plic)
//                9. SoC Bus Interconnect, Boot ROM, Main RAM, and RAMDisk
// ============================================================================

module spark_soc_top #(
    parameter logic [31:0] RESET_ADDR     = 32'h0000_0000,
    parameter int          MEM_DEPTH      = 2048,
    parameter              INIT_FILE      = "sw/bootrom/bootrom.hex",
    parameter int          RAM_DEPTH      = 65536,
    parameter              RAM_INIT_FILE  = "sw/xv6/kernel.hex",
    parameter int          RAMDISK_DEPTH  = 65536,
    parameter              DISK_INIT_FILE = "sw/xv6/fs.hex"
) (
    input  logic        clk,
    input  logic        pixel_clk,
    input  logic        rst_n,

    // Serial Communication
    output logic        uart_tx,
    input  logic        uart_rx,

    // Mouse / User Interface
    input  logic [9:0]  mouse_x,
    input  logic [8:0]  mouse_y,
    input  logic [2:0]  mouse_btn,

    // Video Output Interface
    output logic        vga_hsync,
    output logic        vga_vsync,
    output logic        vga_display_on,
    output logic [3:0]  vga_r,
    output logic [3:0]  vga_g,
    output logic [3:0]  vga_b,

    // Debug / Observation Ports
    output logic [31:0] dbg_pc,
    output logic [31:0] dbg_instr,
    output logic [31:0] dbg_wb_data,
    output logic        dbg_reg_write,
    output logic        pim_busy,
    output logic        pim_irq,
    output logic        dbg_paging_on,
    output logic        dbg_smode
);

    import riscv_pkg::*;

    // ========================================================================
    // Internal Bus & Memory Wires
    // ========================================================================
    logic [31:0] cpu_mem_addr;
    logic        cpu_mem_read;
    logic        cpu_mem_write;
    logic [31:0] cpu_mem_wdata;
    logic [31:0] cpu_mem_rdata;

    // Peripheral Chip Selects
    /* verilator lint_off UNUSEDSIGNAL */
    logic cs_rom;
    /* verilator lint_on UNUSEDSIGNAL */
    logic cs_uart;
    logic cs_clint;
    logic cs_plic;
    logic cs_ram;
    logic cs_pim;
    logic cs_vga;
    logic cs_disk;

    // Peripheral Read Data
    logic [31:0] rdata_rom;
    logic [31:0] rdata_uart;
    logic [31:0] rdata_clint;
    logic [31:0] rdata_plic;
    logic [31:0] rdata_ram;
    logic [31:0] rdata_pim;
    logic [31:0] rdata_vga;
    logic [31:0] rdata_disk;
    logic [31:0] ram_instr_rdata;
    logic [31:0] bus_master_addr;

    // Interrupts
    logic timer_irq;
    /* verilator lint_off UNUSEDSIGNAL */
    logic software_irq;
    /* verilator lint_on UNUSEDSIGNAL */
    logic uart_irq;
    logic external_irq;

    // Custom Instruction & PIM Interface
    logic        cpu_pim_is_custom;
    logic        cpu_pim_valid;
    logic        cpu_pim_illegal;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        cpu_pim_ready;
    /* verilator lint_on UNUSEDSIGNAL */
    pim_op_t     cpu_pim_op;
    logic [31:0] cpu_pim_rs1;
    logic [31:0] cpu_pim_rs2;
    logic [31:0] cpu_pim_rd;
    logic        cpu_pim_done;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] dbg_alu_result;
    logic        dbg_stall;
    logic        dbg_flush;
    logic [19:0] vga_pixel_addr;
    /* verilator lint_on UNUSEDSIGNAL */

    logic [1:0]  cpu_priv_mode;
    logic [31:0] cpu_satp;

    // Stage A: External Stall, Trap, MMU, Cache & PIM Handshake Wires
    logic        ext_stall;
    logic        ext_page_fault;
    logic [30:0] ext_page_fault_cause;
    logic [31:0] ext_page_fault_pc;
    logic [31:0] ext_page_fault_val;
    logic        ext_pim_wb_en;
    logic [31:0] ext_pim_wb_data;
    logic [31:0] ext_instr_rdata;
    logic        pim_illegal_ex;

    // ========================================================================
    // 1. Processor Core (5-Stage Pipelined RV32I)
    // ========================================================================
    cpu_pipe #(
        .RESET_ADDR      (RESET_ADDR),
        .MEM_DEPTH       (MEM_DEPTH),
        .INIT_FILE       (INIT_FILE),
        .USE_INTERNAL_MEM(1'b0)
    ) u_cpu (
        .clk                  (clk),
        .rst_n                (rst_n),
        .timer_irq            (timer_irq),
        .external_irq         (external_irq),
        .priv_mode_out        (cpu_priv_mode),
        .satp_out             (cpu_satp),
        .ext_mem_rdata        (cpu_mem_rdata),
        .ext_instr_rdata      (ext_instr_rdata),
        .ext_stall            (ext_stall),
        .ext_illegal_instr    (pim_illegal_ex),
        .ext_page_fault       (ext_page_fault),
        .ext_page_fault_cause (ext_page_fault_cause),
        .ext_page_fault_pc    (ext_page_fault_pc),
        .ext_page_fault_val   (ext_page_fault_val),
        .ext_pim_wb_en        (ext_pim_wb_en),
        .ext_pim_wb_data      (ext_pim_wb_data),
        .dbg_pc               (dbg_pc),
        .dbg_instr            (dbg_instr),
        .dbg_alu_result       (dbg_alu_result),
        .dbg_wb_data          (dbg_wb_data),
        .dbg_reg_write        (dbg_reg_write),
        .dbg_stall            (dbg_stall),
        .dbg_flush            (dbg_flush)
    );

    // Memory stage connections
    assign cpu_mem_addr  = u_cpu.alu_result_mem;
    assign cpu_mem_write = u_cpu.mem_write_mem;
    assign cpu_mem_read  = u_cpu.mem_read_mem;
    assign cpu_mem_wdata = u_cpu.write_data_mem;

    // ========================================================================
    // 2. Custom Instruction Decoder & PIM EX-Stage Handshake
    // ========================================================================
    custom_decoder u_custom_decoder (
        .instr         (u_cpu.instr_ex),
        .is_custom     (cpu_pim_is_custom),
        .pim_op        (cpu_pim_op),
        .pim_valid     (cpu_pim_valid),
        .illegal_custom(cpu_pim_illegal)
    );

    wire pim_valid_ex   = cpu_pim_is_custom && cpu_pim_valid && !u_cpu.trap_redirect;
    assign pim_illegal_ex = cpu_pim_is_custom && cpu_pim_illegal;

    assign cpu_pim_rs1 = u_cpu.fwd_rs1_data;
    assign cpu_pim_rs2 = u_cpu.fwd_rs2_data;

    logic        pim_dispatched_q;
    logic        pim_done_q;
    logic [31:0] pim_rd_q;

    wire pim_cmd_pulse = pim_valid_ex && !pim_dispatched_q && !pim_done_q;
    wire pim_stall     = pim_valid_ex && !pim_done_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pim_dispatched_q <= 1'b0;
            pim_done_q       <= 1'b0;
            pim_rd_q         <= 32'b0;
        end else if (!ext_stall) begin
            pim_dispatched_q <= 1'b0;
            pim_done_q       <= 1'b0;
        end else begin
            if (pim_cmd_pulse) begin
                pim_dispatched_q <= 1'b1;
            end
            if (cpu_pim_done) begin
                pim_done_q <= 1'b1;
                pim_rd_q   <= cpu_pim_rd;
            end
        end
    end

    assign ext_pim_wb_en   = pim_done_q && ((cpu_pim_op == PIM_VSUM) || (cpu_pim_op == PIM_VMAC));
    assign ext_pim_wb_data = pim_rd_q;

    // ========================================================================
    // 3. Sv32 MMU (with TLB) + L1 ICache + L1 DCache Integration
    // ========================================================================
    wire sv32_active   = cpu_satp[31] && (cpu_priv_mode != PRIV_M);
    wire sfence_vma_ex = (u_cpu.opcode_ex == OP_SYSTEM) && (u_cpu.funct3_ex == 3'b000) &&
                         (u_cpu.instr_ex[31:25] == 7'b0001001);

    wire data_req_active = (cpu_mem_read || cpu_mem_write) && u_cpu.is_ext_mem;
    wire if_req_active   = dbg_pc[31] || sv32_active;

    // Cached 1-entry IF page translation to avoid walking on every sequential fetch
    logic        if_xlated_valid_q;
    logic [19:0] if_xlated_vpn_q;
    logic [19:0] if_xlated_ppn_q;
    logic [31:0] prev_satp_q;
    logic [1:0]  prev_priv_q;

    // Latched data translation for the current stalled MEM instruction
    logic        data_xlated_q;
    logic [31:0] data_paddr_q;

    // MMU signals
    logic        mmu_req_valid;
    logic [31:0] mmu_vaddr;
    logic [1:0]  mmu_access_type;
    logic [31:0] mmu_paddr;
    logic        mmu_paddr_valid;
    logic        mmu_page_fault;
    logic        mmu_stall_out;
    logic        mmu_walk_req;
    logic [31:0] mmu_walk_paddr;
    logic [31:0] mmu_walk_rdata;
    logic        mmu_walk_ready;

    logic        mmu_busy_q;
    logic        mmu_owner_data_q;

    wire need_data_xlate = sv32_active && data_req_active && !data_xlated_q;
    wire need_if_xlate   = sv32_active && if_req_active &&
                           (!if_xlated_valid_q || (if_xlated_vpn_q != dbg_pc[31:12]));

    assign mmu_req_valid   = !mmu_busy_q && (need_data_xlate || need_if_xlate);
    assign mmu_vaddr       = need_data_xlate ? cpu_mem_addr : dbg_pc;
    assign mmu_access_type = need_data_xlate ? (cpu_mem_write ? 2'b01 : 2'b00) : 2'b10;

    mmu_sv32 u_mmu (
        .clk         (clk),
        .rst_n       (rst_n),
        .satp        (cpu_satp),
        .priv_mode   (cpu_priv_mode),
        .sfence_vma  (sfence_vma_ex),
        .req_valid   (mmu_req_valid),
        .vaddr       (mmu_vaddr),
        .access_type (mmu_access_type),
        .paddr       (mmu_paddr),
        .paddr_valid (mmu_paddr_valid),
        .page_fault  (mmu_page_fault),
        .stall       (mmu_stall_out),
        .walk_req    (mmu_walk_req),
        .walk_paddr  (mmu_walk_paddr),
        .walk_rdata  (mmu_walk_rdata),
        .walk_ready  (mmu_walk_ready)
    );

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            mmu_busy_q        <= 1'b0;
            mmu_owner_data_q  <= 1'b0;
            data_xlated_q     <= 1'b0;
            data_paddr_q      <= 32'b0;
            if_xlated_valid_q <= 1'b0;
            if_xlated_vpn_q   <= 20'b0;
            if_xlated_ppn_q   <= 20'b0;
            prev_satp_q       <= 32'b0;
            prev_priv_q       <= PRIV_M;
        end else begin
            prev_satp_q <= cpu_satp;
            prev_priv_q <= cpu_priv_mode;

            if (sfence_vma_ex || (cpu_satp != prev_satp_q) || (cpu_priv_mode != prev_priv_q)) begin
                if_xlated_valid_q <= 1'b0;
            end

            if (!mmu_busy_q && mmu_req_valid) begin
                mmu_busy_q       <= 1'b1;
                mmu_owner_data_q <= need_data_xlate;
            end else if (mmu_busy_q && (mmu_paddr_valid || mmu_page_fault)) begin
                mmu_busy_q <= 1'b0;
                if (mmu_paddr_valid) begin
                    if (mmu_owner_data_q) begin
                        data_xlated_q <= 1'b1;
                        data_paddr_q  <= mmu_paddr;
                    end else begin
                        if_xlated_valid_q <= 1'b1;
                        if_xlated_vpn_q   <= dbg_pc[31:12];
                        if_xlated_ppn_q   <= mmu_paddr[31:12];
                    end
                end
            end

            if (!ext_stall || ext_page_fault) begin
                data_xlated_q <= 1'b0;
            end
        end
    end

    // Page fault propagation (releases stall so trap_ctrl redirects PC)
    assign ext_page_fault       = mmu_busy_q && mmu_page_fault;
    assign ext_page_fault_cause = mmu_owner_data_q
                                ? (cpu_mem_write ? 31'd15 : 31'd13)
                                : 31'd12;
    assign ext_page_fault_pc    = mmu_owner_data_q ? u_cpu.pc_mem : dbg_pc;
    assign ext_page_fault_val   = mmu_owner_data_q ? cpu_mem_addr : dbg_pc;

    wire mmu_stall = (need_data_xlate || need_if_xlate || mmu_busy_q || mmu_stall_out) && !ext_page_fault;

    // Effective physical addresses after MMU (or direct bypass)
    wire [31:0] eff_data_paddr = sv32_active ? data_paddr_q : cpu_mem_addr;
    wire [31:0] eff_if_paddr   = sv32_active ? {if_xlated_ppn_q, dbg_pc[11:0]} : dbg_pc;

    // L1 Instruction Cache (refills via main_ram Port B)
    logic        icache_req_valid;
    logic [31:0] icache_rdata;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        icache_hit;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        icache_stall;
    logic        icache_mem_req;
    logic [31:0] icache_mem_addr;
    logic        icache_bus_valid_q;

    assign icache_req_valid = if_req_active && (!sv32_active || (if_xlated_valid_q && if_xlated_vpn_q == dbg_pc[31:12])) &&
                              !ext_page_fault && !u_cpu.trap_redirect;

    icache u_icache (
        .clk       (clk),
        .rst_n     (rst_n),
        .req_valid (icache_req_valid),
        .addr      (eff_if_paddr),
        .rdata     (icache_rdata),
        .hit       (icache_hit),
        .stall     (icache_stall),
        .mem_req   (icache_mem_req),
        .mem_addr  (icache_mem_addr),
        .mem_rdata (ram_instr_rdata),
        .mem_valid (icache_bus_valid_q)
    );

    always_ff @(posedge clk) begin
        if (!rst_n) icache_bus_valid_q <= 1'b0;
        else        icache_bus_valid_q <= icache_mem_req && !icache_bus_valid_q;
    end

    // Boot ROM (0x0000_0000) instantiated once at SoC top for IF and bus reads
    logic [31:0] bootrom_if_instr;
    instr_mem #(
        .DEPTH     (MEM_DEPTH),
        .INIT_FILE (INIT_FILE)
    ) u_bootrom (
        .addr  (cs_rom ? bus_master_addr : dbg_pc),
        .instr (bootrom_if_instr)
    );

    assign ext_instr_rdata = dbg_pc[31] ? icache_rdata : bootrom_if_instr;

    // L1 Data Cache (refills/MMIO via bus_interconnect; also serves coherent MMU page walks)
    logic        dcache_req_valid;
    logic [31:0] dcache_rdata;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        dcache_hit;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        dcache_stall;
    logic        dcache_mem_req;
    logic        dcache_mem_we;
    logic [31:0] dcache_mem_addr;
    logic [31:0] dcache_mem_wdata;
    logic [31:0] bus_rdata_mux;
    logic        dcache_bus_valid_q;

    wire dcache_for_walk = mmu_walk_req;
    assign dcache_req_valid = dcache_for_walk ||
                              (data_req_active && (!sv32_active || data_xlated_q) && !ext_page_fault && !icache_stall && !pim_stall);

    dcache u_dcache (
        .clk       (clk),
        .rst_n     (rst_n),
        .req_valid (dcache_req_valid),
        .we        (dcache_for_walk ? 1'b0 : cpu_mem_write),
        .funct3    (dcache_for_walk ? 3'b010 : u_cpu.funct3_mem),
        .addr      (dcache_for_walk ? mmu_walk_paddr : eff_data_paddr),
        .wdata     (cpu_mem_wdata),
        .rdata     (dcache_rdata),
        .hit       (dcache_hit),
        .stall     (dcache_stall),
        .mem_req   (dcache_mem_req),
        .mem_we    (dcache_mem_we),
        .mem_addr  (dcache_mem_addr),
        .mem_wdata (dcache_mem_wdata),
        .mem_rdata (bus_rdata_mux),
        .mem_valid (dcache_bus_valid_q),
        .mem_ready (dcache_bus_valid_q)
    );

    assign cpu_mem_rdata = dcache_rdata;

    // Unified External Pipeline Stall
    assign ext_stall = (mmu_stall || icache_stall || dcache_stall || pim_stall) && !ext_page_fault;

    // ========================================================================
    // 4. Bus Interconnect (Driven by L1 DCache, including coherent MMU walks)
    // ========================================================================
    assign      bus_master_addr  = dcache_mem_addr;
    wire        bus_master_read  = dcache_mem_req && !dcache_mem_we;
    wire        bus_master_write = dcache_mem_req &&  dcache_mem_we && !dcache_bus_valid_q;
    wire [31:0] bus_master_wdata = dcache_mem_wdata;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            dcache_bus_valid_q <= 1'b0;
        end else begin
            dcache_bus_valid_q <= dcache_mem_req && !dcache_bus_valid_q;
        end
    end
    assign mmu_walk_ready = mmu_walk_req && !dcache_stall;
    assign mmu_walk_rdata = dcache_rdata;

    bus_interconnect u_bus (
        .master_addr       (bus_master_addr),
        .master_read_en    (bus_master_read),
        .master_write_en   (bus_master_write),
        .master_write_data (bus_master_wdata),
        .master_read_data  (bus_rdata_mux),

        .cs_rom            (cs_rom),
        .rdata_rom         (rdata_rom),

        .cs_uart           (cs_uart),
        .rdata_uart        (rdata_uart),

        .cs_clint          (cs_clint),
        .rdata_clint       (rdata_clint),

        .cs_plic           (cs_plic),
        .rdata_plic        (rdata_plic),

        .cs_ram            (cs_ram),
        .rdata_ram         (rdata_ram),

        .cs_pim            (cs_pim),
        .rdata_pim         (rdata_pim),

        .cs_vga            (cs_vga),
        .rdata_vga         (rdata_vga),

        .cs_disk           (cs_disk),
        .rdata_disk        (rdata_disk)
    );

    // ========================================================================
    // 5. Processing-In-Memory (PIM) Subsystem (0x3000_0000)
    // ========================================================================
    pim_top #(
        .BUFFER_LINES(64)
    ) u_pim (
        .clk          (clk),
        .rst_n        (rst_n),
        .cpu_cmd_valid(pim_cmd_pulse),
        .cpu_cmd_ready(cpu_pim_ready),
        .cpu_cmd_op   (cpu_pim_op),
        .cpu_cmd_rs1  (cpu_pim_rs1),
        .cpu_cmd_rs2  (cpu_pim_rs2),
        .cpu_cmd_rd   (cpu_pim_rd),
        .cpu_cmd_done (cpu_pim_done),
        .bus_cs       (cs_pim),
        .bus_we       (bus_master_write),
        .bus_re       (bus_master_read),
        .bus_addr     (bus_master_addr),
        .bus_wdata    (bus_master_wdata),
        .bus_rdata    (rdata_pim),
        .pim_busy     (pim_busy),
        .pim_irq      (pim_irq)
    );

    // ========================================================================
    // 6. Software-Rendered Display Controller (0xF000_0000)
    // ========================================================================
    vga_ctrl #(
        .H_DISPLAY    (640),
        .H_FRONT_PORCH(16),
        .H_SYNC_PULSE (96),
        .H_BACK_PORCH (48),
        .H_TOTAL      (800),
        .V_DISPLAY    (480),
        .V_FRONT_PORCH(10),
        .V_SYNC_PULSE (2),
        .V_BACK_PORCH (33),
        .V_TOTAL      (525),
        .FB_WIDTH     (320),
        .FB_HEIGHT    (240),
        .FB_SIZE      (320 * 240)
    ) u_vga (
        .clk       (clk),
        .rst_n     (rst_n),
        .bus_cs    (cs_vga),
        .bus_we    (bus_master_write),
        .bus_re    (bus_master_read),
        .bus_addr  (bus_master_addr),
        .bus_wdata (bus_master_wdata),
        .bus_rdata (rdata_vga),
        .pixel_clk (pixel_clk),
        .hsync     (vga_hsync),
        .vsync     (vga_vsync),
        .display_on(vga_display_on),
        .vga_r     (vga_r),
        .vga_g     (vga_g),
        .vga_b     (vga_b),
        .pixel_addr(vga_pixel_addr)
    );

    // ========================================================================
    // 7. 16550 UART (0x1000_0000)
    // ========================================================================
    uart #(
        .CLKS_PER_BIT(16)
    ) u_uart (
        .clk        (clk),
        .rst_n      (rst_n),
        .cs         (cs_uart),
        .read_en    (bus_master_read),
        .write_en   (bus_master_write),
        .addr       (bus_master_addr[2:0]),
        .write_data (bus_master_wdata),
        .read_data  (rdata_uart),
        .tx         (uart_tx),
        .rx         (uart_rx),
        .mouse_x    (mouse_x),
        .mouse_y    (mouse_y),
        .mouse_btn  (mouse_btn),
        .uart_irq   (uart_irq)
    );

    // ========================================================================
    // 8. CLINT (0x2000_0000)
    // ========================================================================
    clint u_clint (
        .clk          (clk),
        .rst_n        (rst_n),
        .cs           (cs_clint),
        .read_en      (bus_master_read),
        .write_en     (bus_master_write),
        .addr         (bus_master_addr[15:0]),
        .write_data   (bus_master_wdata),
        .read_data    (rdata_clint),
        .timer_irq    (timer_irq),
        .software_irq (software_irq)
    );

    // ========================================================================
    // 9. PLIC (0xC000_0000)
    // ========================================================================
    plic #(
        .NUM_SOURCES(4)
    ) u_plic (
        .clk          (clk),
        .rst_n        (rst_n),
        .cs           (cs_plic),
        .read_en      (bus_master_read),
        .write_en     (bus_master_write),
        .addr         (bus_master_addr[23:0]),
        .write_data   (bus_master_wdata),
        .read_data    (rdata_plic),
        .irq_sources  ({pim_irq, 1'b0, uart_irq}), // Source 3=PIM, Source 2=Reserved, Source 1=UART
        .external_irq (external_irq)
    );

    // ========================================================================
    // 10. Main System RAM (0x8000_0000 - 0x87FF_FFFF)
    // ========================================================================
    // Note: MMIO/cacheable accesses through dcache use full-word (3'b010) on refill/writeback;
    // dcache handles SB/SH/SW byte-lane merging internally.
    main_ram #(
        .DEPTH    (RAM_DEPTH),
        .INIT_FILE(RAM_INIT_FILE)
    ) u_ram (
        .clk        (clk),
        .rst_n      (rst_n),
        .bus_cs     (cs_ram),
        .bus_re     (bus_master_read),
        .bus_we     (bus_master_write),
        .bus_funct3 (3'b010),
        .bus_addr   (bus_master_addr),
        .bus_wdata  (bus_master_wdata),
        .bus_rdata  (rdata_ram),
        .instr_addr (icache_mem_addr),
        .instr_rdata(ram_instr_rdata)
    );

    // ========================================================================
    // 11. RAMDisk Storage Controller (0x4000_0000 - 0x4FFF_FFFF)
    // ========================================================================
    ramdisk #(
        .SECTOR_SIZE(512),
        .NUM_SECTORS(RAMDISK_DEPTH / 128),
        .INIT_FILE  (DISK_INIT_FILE)
    ) u_ramdisk (
        .clk       (clk),
        .rst_n     (rst_n),
        .cs        (cs_disk),
        .read_en   (bus_master_read),
        .write_en  (bus_master_write),
        .addr      (bus_master_addr),
        .write_data(bus_master_wdata),
        .read_data (rdata_disk)
    );

    assign rdata_rom     = bootrom_if_instr;
    assign dbg_paging_on = cpu_satp[31];
    assign dbg_smode     = (cpu_priv_mode == PRIV_S);

endmodule
