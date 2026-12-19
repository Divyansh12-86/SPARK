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
    output logic        pim_irq
);

    import riscv_pkg::*;
    import axi4_pkg::*;

    // ========================================================================
    // Internal Bus & Memory Wires
    // ========================================================================
    logic [31:0] cpu_mem_addr;
    logic        cpu_mem_read;
    logic        cpu_mem_write;
    logic [31:0] cpu_mem_wdata;
    logic [31:0] cpu_mem_rdata;

    // Peripheral Chip Selects
    logic cs_rom;
    logic cs_uart;
    logic cs_clint;
    logic cs_plic;
    /* verilator lint_off UNUSEDSIGNAL */
    logic cs_ram;
    /* verilator lint_on UNUSEDSIGNAL */
    logic cs_pim;
    logic cs_vga;
    logic cs_disk;
    logic cs_perf;
    logic cs_blk_dma;
    logic cs_gpu;

    // Peripheral Read Data
    logic [31:0] rdata_rom;
    logic [31:0] rdata_uart;
    logic [31:0] rdata_clint;
    logic [31:0] rdata_plic;
    logic [31:0] rdata_pim;
    logic [31:0] rdata_vga;
    logic [31:0] rdata_disk;
    logic [31:0] rdata_perf;
    logic [31:0] rdata_blk_dma;
    logic [31:0] rdata_gpu;
    logic [31:0] bootrom_if_instr;
    logic [31:0] bus_master_addr;

    // Interrupts
    logic timer_irq;
    /* verilator lint_off UNUSEDSIGNAL */
    logic software_irq;
    /* verilator lint_on UNUSEDSIGNAL */
    logic uart_irq;
    logic blk_dma_irq;
    logic gpu_done_irq;
    logic external_irq;

    // Storage DMA & 2D GPU Hooks
    logic        dma_doorbell_pulse;
    logic        gpu_doorbell_pulse;
    logic        dma_coh_ready_q;
    logic        gpu_coh_ready_q;
    logic        dma_active;
    logic        gpu_active;
    logic [31:0] dma_xfer_cnt;
    logic [31:0] gpu_cmd_cnt;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0] fb_front_base_out;
    /* verilator lint_on UNUSEDSIGNAL */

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
    logic        dbg_instret;

    // ========================================================================
    // 1. Processor Core (5-Stage Pipelined RV32I, USE_INTERNAL_MEM = 0)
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
        .dbg_flush            (dbg_flush),
        .dbg_instret          (dbg_instret)
    );

    // Boot ROM (0x0000_0000) for IF and MMIO bus reads
    instr_mem #(
        .DEPTH     (MEM_DEPTH),
        .INIT_FILE (INIT_FILE)
    ) u_bootrom (
        .addr  (cs_rom ? bus_master_addr : dbg_pc),
        .instr (bootrom_if_instr)
    );
    assign rdata_rom = bootrom_if_instr;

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

    // L1 Instruction Cache (refills via AXI4 M0 -> L2 -> Banked DRAM)
    logic        icache_req_valid;
    logic [31:0] icache_rdata;
    logic        icache_hit;
    logic        icache_stall;
    logic        icache_mem_req;
    logic [31:0] icache_mem_addr;
    logic        icache_ack_q;
    logic [31:0] m0_rdata_q;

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
        .mem_rdata (m0_rdata_q),
        .mem_valid (icache_ack_q)
    );

    assign ext_instr_rdata = dbg_pc[31] ? icache_rdata : bootrom_if_instr;

    // L1 Data Cache (refills/MMIO via AXI4 M0; also serves coherent MMU page walks)
    logic        dcache_req_valid;
    logic [31:0] dcache_rdata;
    logic        dcache_hit;
    logic        dcache_stall;
    logic        dcache_mem_req;
    logic        dcache_mem_we;
    logic [31:0] dcache_mem_addr;
    logic [31:0] dcache_mem_wdata;
    logic        dcache_ack_q;
    logic        dcache_flush_req;
    logic        dcache_flush_done;

    // Latch owner (MMU page walk vs CPU) so addr/we/funct3 never switch mid-REFILL/WRITEBACK
    logic dcache_owner_walk_q;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            dcache_owner_walk_q <= 1'b0;
        end else if (u_dcache.state == 3'b000) begin
            dcache_owner_walk_q <= mmu_walk_req;
        end
    end

    wire dcache_for_walk = (u_dcache.state == 3'b000) ? mmu_walk_req : dcache_owner_walk_q;
    assign dcache_req_valid = dcache_for_walk ||
                              (data_req_active && (!sv32_active || data_xlated_q) && !ext_page_fault && !icache_stall && !pim_stall);

    dcache u_dcache (
        .clk        (clk),
        .rst_n      (rst_n),
        .req_valid  (dcache_req_valid),
        .we         (dcache_for_walk ? 1'b0 : cpu_mem_write),
        .funct3     (dcache_for_walk ? 3'b010 : u_cpu.funct3_mem),
        .addr       (dcache_for_walk ? mmu_walk_paddr : eff_data_paddr),
        .wdata      (cpu_mem_wdata),
        .rdata      (dcache_rdata),
        .hit        (dcache_hit),
        .stall      (dcache_stall),
        .mem_req    (dcache_mem_req),
        .mem_we     (dcache_mem_we),
        .mem_addr   (dcache_mem_addr),
        .mem_wdata  (dcache_mem_wdata),
        .mem_rdata  (m0_rdata_q),
        .mem_valid  (dcache_ack_q),
        .mem_ready  (dcache_ack_q),
        .flush_req  (dcache_flush_req),
        .flush_done (dcache_flush_done)
    );

    assign cpu_mem_rdata = dcache_rdata;

    // Unified External Pipeline Stall
    assign ext_stall = (mmu_stall || icache_stall || dcache_stall || pim_stall) && !ext_page_fault;

    assign mmu_walk_ready = mmu_walk_req && dcache_for_walk && !dcache_stall && dcache_hit;
    assign mmu_walk_rdata = dcache_rdata;

    // ========================================================================
    // 4. AXI4 Crossbar, L2 Cache, Banked DRAM & Coherence FSM
    // ========================================================================
    localparam int AXI_MASTERS = 4;
    localparam int AXI_SLAVES  = 2;

    logic     [AXI_MASTERS-1:0] xbar_m_awvalid, xbar_m_awready;
    axi4_aw_t [AXI_MASTERS-1:0] xbar_m_aw;
    logic     [AXI_MASTERS-1:0] xbar_m_wvalid,  xbar_m_wready;
    axi4_w_t  [AXI_MASTERS-1:0] xbar_m_w;
    logic     [AXI_MASTERS-1:0] xbar_m_bvalid,  xbar_m_bready;
    axi4_b_t  [AXI_MASTERS-1:0] xbar_m_b;
    logic     [AXI_MASTERS-1:0] xbar_m_arvalid, xbar_m_arready;
    axi4_ar_t [AXI_MASTERS-1:0] xbar_m_ar;
    logic     [AXI_MASTERS-1:0] xbar_m_rvalid,  xbar_m_rready;
    axi4_r_t  [AXI_MASTERS-1:0] xbar_m_r;

    logic     [AXI_SLAVES-1:0]  xbar_s_awvalid, xbar_s_awready;
    axi4_aw_t [AXI_SLAVES-1:0]  xbar_s_aw;
    logic     [AXI_SLAVES-1:0]  xbar_s_wvalid,  xbar_s_wready;
    axi4_w_t  [AXI_SLAVES-1:0]  xbar_s_w;
    logic     [AXI_SLAVES-1:0]  xbar_s_bvalid,  xbar_s_bready;
    axi4_b_t  [AXI_SLAVES-1:0]  xbar_s_b;
    logic     [AXI_SLAVES-1:0]  xbar_s_arvalid, xbar_s_arready;
    axi4_ar_t [AXI_SLAVES-1:0]  xbar_s_ar;
    logic     [AXI_SLAVES-1:0]  xbar_s_rvalid,  xbar_s_rready;
    axi4_r_t  [AXI_SLAVES-1:0]  xbar_s_r;

    // L1 (DCache/ICache) -> AXI4 M0 Adapter
    typedef enum logic [2:0] {
        M0_IDLE    = 3'd0,
        M0_WR_AW_W = 3'd1,
        M0_WR_B    = 3'd2,
        M0_RD_AR   = 3'd3,
        M0_RD_R    = 3'd4
    } m0_state_t;

    m0_state_t   m0_state;
    logic        m0_owner_dc_q;
    logic [31:0] m0_addr_q;
    logic [31:0] m0_wdata_q;
    logic        m0_aw_done_q, m0_w_done_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            m0_state      <= M0_IDLE;
            m0_owner_dc_q <= 1'b1;
            m0_addr_q     <= 32'b0;
            m0_wdata_q    <= 32'b0;
            m0_aw_done_q  <= 1'b0;
            m0_w_done_q   <= 1'b0;
            dcache_ack_q  <= 1'b0;
            icache_ack_q  <= 1'b0;
            m0_rdata_q    <= 32'b0;
        end else begin
            dcache_ack_q <= 1'b0;
            icache_ack_q <= 1'b0;
            case (m0_state)
                M0_IDLE: begin
                    m0_aw_done_q <= 1'b0;
                    m0_w_done_q  <= 1'b0;
                    if (dcache_mem_req && !dcache_ack_q) begin
                        m0_owner_dc_q <= 1'b1;
                        m0_addr_q     <= dcache_mem_addr;
                        m0_wdata_q    <= dcache_mem_wdata;
                        m0_state      <= dcache_mem_we ? M0_WR_AW_W : M0_RD_AR;
                    end else if (icache_mem_req && !icache_ack_q) begin
                        m0_owner_dc_q <= 1'b0;
                        m0_addr_q     <= icache_mem_addr;
                        m0_state      <= M0_RD_AR;
                    end
                end

                M0_WR_AW_W: begin
                    if (xbar_m_awvalid[0] && xbar_m_awready[0]) m0_aw_done_q <= 1'b1;
                    if (xbar_m_wvalid[0]  && xbar_m_wready[0])  m0_w_done_q  <= 1'b1;
                    if ((m0_aw_done_q || (xbar_m_awvalid[0] && xbar_m_awready[0])) &&
                        (m0_w_done_q  || (xbar_m_wvalid[0]  && xbar_m_wready[0]))) begin
                        m0_state <= M0_WR_B;
                    end
                end

                M0_WR_B: begin
                    if (xbar_m_bvalid[0]) begin
                        dcache_ack_q <= 1'b1;
                        m0_state     <= M0_IDLE;
                    end
                end

                M0_RD_AR: begin
                    if (xbar_m_arvalid[0] && xbar_m_arready[0]) begin
                        m0_state <= M0_RD_R;
                    end
                end

                M0_RD_R: begin
                    if (xbar_m_rvalid[0]) begin
                        m0_rdata_q <= xbar_m_r[0].data;
                        if (m0_owner_dc_q) dcache_ack_q <= 1'b1;
                        else               icache_ack_q <= 1'b1;
                        m0_state <= M0_IDLE;
                    end
                end

                default: m0_state <= M0_IDLE;
            endcase
        end
    end

    assign xbar_m_awvalid[0] = (m0_state == M0_WR_AW_W) && !m0_aw_done_q;
    assign xbar_m_aw[0]      = '{id:4'd0, addr:m0_addr_q, len:8'd0, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
    assign xbar_m_wvalid[0]  = (m0_state == M0_WR_AW_W) && !m0_w_done_q;
    assign xbar_m_w[0]       = '{data:m0_wdata_q, strb:4'hF, last:1'b1};
    assign xbar_m_bready[0]  = (m0_state == M0_WR_B);
    assign xbar_m_arvalid[0] = (m0_state == M0_RD_AR);
    assign xbar_m_ar[0]      = '{id:4'd0, addr:m0_addr_q, len:8'd0, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
    assign xbar_m_rready[0]  = (m0_state == M0_RD_R);

    // M1 tied off (PIM uses direct 256-bit near-memory DRAM port)
    // M2 = Storage DMA (u_blk_dma), M3 = 2D GPU (u_gpu)
    assign xbar_m_awvalid[1] = 1'b0;
    assign xbar_m_wvalid[1]  = 1'b0;
    assign xbar_m_bready[1]  = 1'b1;
    assign xbar_m_arvalid[1] = 1'b0;
    assign xbar_m_rready[1]  = 1'b1;
    assign xbar_m_aw[1]      = '0;
    assign xbar_m_w[1]       = '0;
    assign xbar_m_ar[1]      = '0;

    axi4_xbar #(
        .NUM_MASTERS(AXI_MASTERS),
        .NUM_SLAVES (AXI_SLAVES)
    ) u_xbar (
        .clk(clk), .rst_n(rst_n),
        .m_awvalid(xbar_m_awvalid), .m_awready(xbar_m_awready), .m_aw(xbar_m_aw),
        .m_wvalid(xbar_m_wvalid),   .m_wready(xbar_m_wready),   .m_w(xbar_m_w),
        .m_bvalid(xbar_m_bvalid),   .m_bready(xbar_m_bready),   .m_b(xbar_m_b),
        .m_arvalid(xbar_m_arvalid), .m_arready(xbar_m_arready), .m_ar(xbar_m_ar),
        .m_rvalid(xbar_m_rvalid),   .m_rready(xbar_m_rready),   .m_r(xbar_m_r),
        .s_awvalid(xbar_s_awvalid), .s_awready(xbar_s_awready), .s_aw(xbar_s_aw),
        .s_wvalid(xbar_s_wvalid),   .s_wready(xbar_s_wready),   .s_w(xbar_s_w),
        .s_bvalid(xbar_s_bvalid),   .s_bready(xbar_s_bready),   .s_b(xbar_s_b),
        .s_arvalid(xbar_s_arvalid), .s_arready(xbar_s_arready), .s_ar(xbar_s_ar),
        .s_rvalid(xbar_s_rvalid),   .s_rready(xbar_s_rready),   .s_r(xbar_s_r)
    );

    // L2 <-> DRAM AXI4 Wires
    logic     l2_dram_awvalid, l2_dram_awready, l2_dram_wvalid, l2_dram_wready, l2_dram_bvalid, l2_dram_bready;
    axi4_aw_t l2_dram_aw;
    axi4_w_t  l2_dram_w;
    axi4_b_t  l2_dram_b;
    logic     l2_dram_arvalid, l2_dram_arready, l2_dram_rvalid, l2_dram_rready;
    axi4_ar_t l2_dram_ar;
    axi4_r_t  l2_dram_r;

    // Coherence Maintenance FSM (PIM: L1D flush -> L2 CLEAN_INV; DMA/GPU: L1D flush on doorbell & completion)
    logic        pim_coh_req, pim_coh_done_q;
    logic [31:0] pim_coh_base, pim_coh_len;
    logic        l2_maint_req, l2_maint_done;
    logic [1:0]  coh_phase_q;
    logic        dma_active_q, gpu_active_q;
    logic        dma_coh_pend_q, gpu_coh_pend_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            coh_phase_q     <= 2'd0;
            pim_coh_done_q  <= 1'b0;
            dma_coh_ready_q <= 1'b0;
            gpu_coh_ready_q <= 1'b0;
            dma_active_q    <= 1'b0;
            gpu_active_q    <= 1'b0;
            dma_coh_pend_q  <= 1'b0;
            gpu_coh_pend_q  <= 1'b0;
        end else begin
            pim_coh_done_q  <= 1'b0;
            dma_active_q    <= dma_active;
            gpu_active_q    <= gpu_active;

            if (dma_doorbell_pulse) begin
                dma_coh_pend_q  <= 1'b1;
                dma_coh_ready_q <= 1'b0;
            end
            if (gpu_doorbell_pulse) begin
                gpu_coh_pend_q  <= 1'b1;
                gpu_coh_ready_q <= 1'b0;
            end

            case (coh_phase_q)
                2'd0: begin
                    if (pim_coh_req && !pim_coh_done_q && !mmu_walk_req) begin
                        coh_phase_q <= 2'd1;
                    end else if ((dma_coh_pend_q || gpu_coh_pend_q ||
                                  (dma_active_q && !dma_active) ||
                                  (gpu_active_q && !gpu_active)) && !mmu_walk_req) begin
                        coh_phase_q <= 2'd3;
                    end
                end
                2'd1: if (dcache_flush_done) coh_phase_q <= 2'd2;
                2'd2: if (l2_maint_done) begin
                    pim_coh_done_q <= 1'b1;
                    coh_phase_q    <= 2'd0;
                end
                2'd3: if (dcache_flush_done) begin
                    if (dma_coh_pend_q) begin
                        dma_coh_ready_q <= 1'b1;
                        dma_coh_pend_q  <= 1'b0;
                    end
                    if (gpu_coh_pend_q) begin
                        gpu_coh_ready_q <= 1'b1;
                        gpu_coh_pend_q  <= 1'b0;
                    end
                    coh_phase_q <= 2'd0;
                end
                default: coh_phase_q <= 2'd0;
            endcase
        end
    end

    assign dcache_flush_req = (coh_phase_q == 2'd1) || (coh_phase_q == 2'd3);
    assign l2_maint_req     = (coh_phase_q == 2'd2);

    // Hardware Counters Wires
    logic [31:0] l2_hit_cnt, l2_miss_cnt, l2_wb_cnt;
    logic [31:0] dram_row_hit_cnt, dram_row_miss_cnt, dram_row_conflict_cnt, dram_refresh_cnt, dram_axi_beats_cnt;

    logic _unused_top_signals;
    assign _unused_top_signals = &{1'b0,
        xbar_m_awready[1], xbar_m_wready[1], xbar_m_bvalid[1], xbar_m_b[1], xbar_m_b[0],
        xbar_m_arready[1], xbar_m_rvalid[1], xbar_m_r[1], dram_refresh_cnt};
    logic        dram_pim_req, dram_pim_we, dram_pim_ready;
    logic [31:0] dram_pim_addr;
    logic [7:0][31:0] dram_pim_wdata, dram_pim_rdata;
    logic        pim_active;

    l2_cache #(
        .NUM_SETS(256),
        .NUM_WAYS(4)
    ) u_l2 (
        .clk(clk), .rst_n(rst_n),
        .s_awvalid(xbar_s_awvalid[0]), .s_awready(xbar_s_awready[0]), .s_aw(xbar_s_aw[0]),
        .s_wvalid(xbar_s_wvalid[0]),   .s_wready(xbar_s_wready[0]),   .s_w(xbar_s_w[0]),
        .s_bvalid(xbar_s_bvalid[0]),   .s_bready(xbar_s_bready[0]),   .s_b(xbar_s_b[0]),
        .s_arvalid(xbar_s_arvalid[0]), .s_arready(xbar_s_arready[0]), .s_ar(xbar_s_ar[0]),
        .s_rvalid(xbar_s_rvalid[0]),   .s_rready(xbar_s_rready[0]),   .s_r(xbar_s_r[0]),
        .m_awvalid(l2_dram_awvalid),   .m_awready(l2_dram_awready),   .m_aw(l2_dram_aw),
        .m_wvalid(l2_dram_wvalid),     .m_wready(l2_dram_wready),     .m_w(l2_dram_w),
        .m_bvalid(l2_dram_bvalid),     .m_bready(l2_dram_bready),     .m_b(l2_dram_b),
        .m_arvalid(l2_dram_arvalid),   .m_arready(l2_dram_arready),   .m_ar(l2_dram_ar),
        .m_rvalid(l2_dram_rvalid),     .m_rready(l2_dram_rready),     .m_r(l2_dram_r),
        .maint_req(l2_maint_req), .maint_op(2'd3),
        .maint_base(pim_coh_base), .maint_len(pim_coh_len), .maint_done(l2_maint_done),
        .l2_hit_cnt(l2_hit_cnt), .l2_miss_cnt(l2_miss_cnt), .l2_wb_cnt(l2_wb_cnt)
    );

    // S1 -> AXI4-to-Lite Bridge -> MMIO Peripherals
    logic        bus_master_read;
    logic        bus_master_write;
    logic [31:0] bus_master_wdata;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0]  bus_master_wstrb;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [31:0] bus_rdata_mux;

    axi4_to_lite u_axi2lite (
        .clk(clk), .rst_n(rst_n),
        .s_awvalid(xbar_s_awvalid[1]), .s_awready(xbar_s_awready[1]), .s_aw(xbar_s_aw[1]),
        .s_wvalid(xbar_s_wvalid[1]),   .s_wready(xbar_s_wready[1]),   .s_w(xbar_s_w[1]),
        .s_bvalid(xbar_s_bvalid[1]),   .s_bready(xbar_s_bready[1]),   .s_b(xbar_s_b[1]),
        .s_arvalid(xbar_s_arvalid[1]), .s_arready(xbar_s_arready[1]), .s_ar(xbar_s_ar[1]),
        .s_rvalid(xbar_s_rvalid[1]),   .s_rready(xbar_s_rready[1]),   .s_r(xbar_s_r[1]),
        .bus_addr(bus_master_addr), .bus_read_en(bus_master_read),
        .bus_write_en(bus_master_write), .bus_wdata(bus_master_wdata),
        .bus_wstrb(bus_master_wstrb), .bus_rdata(bus_rdata_mux)
    );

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
        .rdata_ram         (32'b0),

        .cs_pim            (cs_pim),
        .rdata_pim         (rdata_pim),

        .cs_vga            (cs_vga),
        .rdata_vga         (rdata_vga),

        .cs_disk           (cs_disk),
        .rdata_disk        (rdata_disk),

        .cs_perf           (cs_perf),
        .rdata_perf        (rdata_perf),

        .cs_blk_dma        (cs_blk_dma),
        .rdata_blk_dma     (rdata_blk_dma),

        .cs_gpu            (cs_gpu),
        .rdata_gpu         (rdata_gpu)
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
        .pim_busy       (pim_busy),
        .pim_irq        (pim_irq),
        .coh_maint_req  (pim_coh_req),
        .coh_maint_base (pim_coh_base),
        .coh_maint_len  (pim_coh_len),
        .coh_maint_done (pim_coh_done_q),
        .dram_pim_req   (dram_pim_req),
        .dram_pim_we    (dram_pim_we),
        .dram_pim_addr  (dram_pim_addr),
        .dram_pim_wdata (dram_pim_wdata),
        .dram_pim_rdata (dram_pim_rdata),
        .dram_pim_ready (dram_pim_ready),
        .pim_active     (pim_active)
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
        .NUM_SOURCES(5)
    ) u_plic (
        .clk          (clk),
        .rst_n        (rst_n),
        .cs           (cs_plic),
        .read_en      (bus_master_read),
        .write_en     (bus_master_write),
        .addr         (bus_master_addr[23:0]),
        .write_data   (bus_master_wdata),
        .read_data    (rdata_plic),
        .irq_sources  ({pim_irq, gpu_done_irq, blk_dma_irq, uart_irq}), // 4=PIM, 3=GPU, 2=BLK_DMA, 1=UART
        .external_irq (external_irq)
    );

    // ========================================================================
    // 10. Cycle-Accurate Banked DRAM Controller (0x8000_0000 - 0x8FFF_FFFF)
    // ========================================================================
    dram_ctrl_model #(
        .DEPTH         (RAM_DEPTH),
        .INIT_FILE     (RAM_INIT_FILE),
        .T_CAS         (10),
        .T_RCD         (10),
        .T_RP          (10),
        .ENABLE_REFRESH(1'b1),
        .T_REFI        (780),
        .T_RFC         (12)
    ) u_dram (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .s_awvalid             (l2_dram_awvalid),
        .s_awready             (l2_dram_awready),
        .s_aw                  (l2_dram_aw),
        .s_wvalid              (l2_dram_wvalid),
        .s_wready              (l2_dram_wready),
        .s_w                   (l2_dram_w),
        .s_bvalid              (l2_dram_bvalid),
        .s_bready              (l2_dram_bready),
        .s_b                   (l2_dram_b),
        .s_arvalid             (l2_dram_arvalid),
        .s_arready             (l2_dram_arready),
        .s_ar                  (l2_dram_ar),
        .s_rvalid              (l2_dram_rvalid),
        .s_rready              (l2_dram_rready),
        .s_r                   (l2_dram_r),
        .pim_req               (dram_pim_req),
        .pim_we                (dram_pim_we),
        .pim_addr              (dram_pim_addr),
        .pim_wdata             (dram_pim_wdata),
        .pim_rdata             (dram_pim_rdata),
        .pim_ready             (dram_pim_ready),
        .dram_row_hit_cnt      (dram_row_hit_cnt),
        .dram_row_miss_cnt     (dram_row_miss_cnt),
        .dram_row_conflict_cnt (dram_row_conflict_cnt),
        .dram_refresh_cnt      (dram_refresh_cnt),
        .dram_axi_beats_cnt    (dram_axi_beats_cnt)
    );

    // ========================================================================
    // 11. RAMDisk Storage Controller (0x4000_0000 - 0x4FFF_FFFF)
    // ========================================================================
    ramdisk #(
        .SECTOR_SIZE(512),
        .NUM_SECTORS(512),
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

    // ========================================================================
    // 11b. VirtIO-blk-Lite DMA Storage Controller (0x6000_0000, AXI4 M2)
    // ========================================================================
    blk_dma_ctrl #(
        .SECTOR_SIZE (512),
        .NUM_SECTORS (512),
        .INIT_FILE   (DISK_INIT_FILE),
        .DEFAULT_SEEK(20)
    ) u_blk_dma (
        .clk            (clk),
        .rst_n          (rst_n),
        .cs             (cs_blk_dma),
        .read_en        (bus_master_read),
        .write_en       (bus_master_write),
        .addr           (bus_master_addr[15:0]),
        .write_data     (bus_master_wdata),
        .read_data      (rdata_blk_dma),
        .m_awvalid      (xbar_m_awvalid[2]),
        .m_awready      (xbar_m_awready[2]),
        .m_aw           (xbar_m_aw[2]),
        .m_wvalid       (xbar_m_wvalid[2]),
        .m_wready       (xbar_m_wready[2]),
        .m_w            (xbar_m_w[2]),
        .m_bvalid       (xbar_m_bvalid[2]),
        .m_bready       (xbar_m_bready[2]),
        .m_b            (xbar_m_b[2]),
        .m_arvalid      (xbar_m_arvalid[2]),
        .m_arready      (xbar_m_arready[2]),
        .m_ar           (xbar_m_ar[2]),
        .m_rvalid       (xbar_m_rvalid[2]),
        .m_rready       (xbar_m_rready[2]),
        .m_r            (xbar_m_r[2]),
        .doorbell_pulse (dma_doorbell_pulse),
        .coh_ready      (dma_coh_ready_q),
        .blk_dma_irq    (blk_dma_irq),
        .dma_active     (dma_active),
        .dma_xfer_cnt   (dma_xfer_cnt)
    );

    // ========================================================================
    // 11c. 2D Command-Queue GPU Blitter (0x7000_0000, AXI4 M3)
    // ========================================================================
    gpu_2d_top u_gpu (
        .clk               (clk),
        .rst_n             (rst_n),
        .cs                (cs_gpu),
        .read_en           (bus_master_read),
        .write_en          (bus_master_write),
        .addr              (bus_master_addr[15:0]),
        .write_data        (bus_master_wdata),
        .read_data         (rdata_gpu),
        .m_awvalid         (xbar_m_awvalid[3]),
        .m_awready         (xbar_m_awready[3]),
        .m_aw              (xbar_m_aw[3]),
        .m_wvalid          (xbar_m_wvalid[3]),
        .m_wready          (xbar_m_wready[3]),
        .m_w               (xbar_m_w[3]),
        .m_bvalid          (xbar_m_bvalid[3]),
        .m_bready          (xbar_m_bready[3]),
        .m_b               (xbar_m_b[3]),
        .m_arvalid         (xbar_m_arvalid[3]),
        .m_arready         (xbar_m_arready[3]),
        .m_ar              (xbar_m_ar[3]),
        .m_rvalid          (xbar_m_rvalid[3]),
        .m_rready          (xbar_m_rready[3]),
        .m_r               (xbar_m_r[3]),
        .vsync_in          (vga_vsync),
        .doorbell_pulse    (gpu_doorbell_pulse),
        .coh_ready         (gpu_coh_ready_q),
        .gpu_done_irq      (gpu_done_irq),
        .fb_front_base_out (fb_front_base_out),
        .gpu_active        (gpu_active),
        .gpu_cmd_cnt       (gpu_cmd_cnt)
    );

    // ========================================================================
    // 12. Hardware Performance Counters (0x5000_0000)
    // ========================================================================
    logic icache_stall_q, dcache_stall_q;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            icache_stall_q <= 1'b0;
            dcache_stall_q <= 1'b0;
        end else begin
            icache_stall_q <= icache_stall;
            dcache_stall_q <= dcache_stall;
        end
    end

    wire evt_l1i_hit  = !ext_stall && icache_req_valid && icache_hit;
    wire evt_l1i_miss = icache_stall && !icache_stall_q && icache_req_valid;
    wire evt_l1d_hit  = !ext_stall && dcache_req_valid && !dcache_for_walk && (eff_data_paddr[31:28] == 4'h8) && dcache_hit;
    wire evt_l1d_miss = dcache_stall && !dcache_stall_q && dcache_req_valid && !dcache_for_walk && (eff_data_paddr[31:28] == 4'h8);

    perf_counters u_perf (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .cs                    (cs_perf),
        .read_en               (bus_master_read),
        .write_en              (bus_master_write),
        .addr                  (bus_master_addr[15:0]),
        .write_data            (bus_master_wdata),
        .read_data             (rdata_perf),
        .evt_instret           (dbg_instret),
        .evt_l1i_hit           (evt_l1i_hit),
        .evt_l1i_miss          (evt_l1i_miss),
        .evt_l1d_hit           (evt_l1d_hit),
        .evt_l1d_miss          (evt_l1d_miss),
        .evt_pim_active        (pim_active),
        .evt_dma_active        (dma_active),
        .evt_gpu_active        (gpu_active),
        .l2_hit_cnt            (l2_hit_cnt),
        .l2_miss_cnt           (l2_miss_cnt),
        .l2_wb_cnt             (l2_wb_cnt),
        .dram_row_hit_cnt      (dram_row_hit_cnt),
        .dram_row_miss_cnt     (dram_row_miss_cnt),
        .dram_row_conflict_cnt (dram_row_conflict_cnt),
        .dram_axi_beats_cnt    (dram_axi_beats_cnt),
        .dma_xfer_cnt          (dma_xfer_cnt),
        .gpu_cmd_cnt           (gpu_cmd_cnt)
    );

endmodule
