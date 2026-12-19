// ============================================================================
// File:        perf_counters.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Hardware Performance Counters MMIO Peripheral (0x5000_0000).
//              Register Map:
//                0x00: Total Cycles
//                0x04: Retired Instructions (instret)
//                0x08: L1I Hits
//                0x0C: L1I Misses
//                0x10: L1D Hits
//                0x14: L1D Misses
//                0x18: L2 Hits
//                0x1C: L2 Misses
//                0x20: L2 Write-backs
//                0x24: DRAM Row Hits
//                0x28: DRAM Row Misses
//                0x2C: DRAM Row Conflicts
//                0x30: AXI4 Memory Data Beats Transferred
//                0x34: PIM Active Cycles
//                0x38: Storage DMA Transfers Completed
//                0x3C: Storage DMA Active Cycles
//                0x40: GPU Commands Executed
//                0x44: GPU Active Cycles
//                0x48: Control (bit 0 = enable [default 1], bit 1 = clear pulse)
// ============================================================================

module perf_counters (
    input  logic        clk,
    input  logic        rst_n,

    // MMIO Slave Interface
    input  logic        cs,
    input  logic        read_en,
    input  logic        write_en,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [15:0] addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] write_data,
    output logic [31:0] read_data,

    // Event Pulse Inputs
    input  logic        evt_instret,
    input  logic        evt_l1i_hit,
    input  logic        evt_l1i_miss,
    input  logic        evt_l1d_hit,
    input  logic        evt_l1d_miss,
    input  logic        evt_pim_active,

    // Live Subsystem Counter Inputs
    input  logic [31:0] l2_hit_cnt,
    input  logic [31:0] l2_miss_cnt,
    input  logic [31:0] l2_wb_cnt,
    input  logic [31:0] dram_row_hit_cnt,
    input  logic [31:0] dram_row_miss_cnt,
    input  logic [31:0] dram_row_conflict_cnt,
    input  logic [31:0] dram_axi_beats_cnt,

    // Stage B2 Storage DMA & GPU Counters
    input  logic        evt_dma_active,
    input  logic        evt_gpu_active,
    input  logic [31:0] dma_xfer_cnt,
    input  logic [31:0] gpu_cmd_cnt
);

    logic _unused_wdata;
    assign _unused_wdata = &{1'b0, write_data[31:2]};

    logic        enable_q;
    logic [31:0] cycles_q;
    logic [31:0] instret_q;
    logic [31:0] l1i_hit_q;
    logic [31:0] l1i_miss_q;
    logic [31:0] l1d_hit_q;
    logic [31:0] l1d_miss_q;
    logic [31:0] pim_cycles_q;
    logic [31:0] dma_cycles_q;
    logic [31:0] gpu_cycles_q;

    // Baseline snapshots for software clear (bit 1 of 0x48)
    logic [31:0] l2_hit_base_q, l2_miss_base_q, l2_wb_base_q;
    logic [31:0] dram_hit_base_q, dram_miss_base_q, dram_conf_base_q, dram_beats_base_q;
    logic [31:0] dma_xfer_base_q, gpu_cmd_base_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            enable_q          <= 1'b1;
            cycles_q          <= 32'b0;
            instret_q         <= 32'b0;
            l1i_hit_q         <= 32'b0;
            l1i_miss_q        <= 32'b0;
            l1d_hit_q         <= 32'b0;
            l1d_miss_q        <= 32'b0;
            pim_cycles_q      <= 32'b0;
            dma_cycles_q      <= 32'b0;
            gpu_cycles_q      <= 32'b0;
            l2_hit_base_q     <= 32'b0;
            l2_miss_base_q    <= 32'b0;
            l2_wb_base_q      <= 32'b0;
            dram_hit_base_q   <= 32'b0;
            dram_miss_base_q  <= 32'b0;
            dram_conf_base_q  <= 32'b0;
            dram_beats_base_q <= 32'b0;
            dma_xfer_base_q   <= 32'b0;
            gpu_cmd_base_q    <= 32'b0;
            read_data         <= 32'b0;
        end else begin
            // Event Counting
            if (enable_q) begin
                cycles_q <= cycles_q + 32'd1;
                if (evt_instret)    instret_q    <= instret_q    + 32'd1;
                if (evt_l1i_hit)    l1i_hit_q    <= l1i_hit_q    + 32'd1;
                if (evt_l1i_miss)   l1i_miss_q   <= l1i_miss_q   + 32'd1;
                if (evt_l1d_hit)    l1d_hit_q    <= l1d_hit_q    + 32'd1;
                if (evt_l1d_miss)   l1d_miss_q   <= l1d_miss_q   + 32'd1;
                if (evt_pim_active) pim_cycles_q <= pim_cycles_q + 32'd1;
                if (evt_dma_active) dma_cycles_q <= dma_cycles_q + 32'd1;
                if (evt_gpu_active) gpu_cycles_q <= gpu_cycles_q + 32'd1;
            end

            // MMIO Write (0x48 control register)
            if (cs && write_en && (addr[7:0] == 8'h48)) begin
                enable_q <= write_data[0];
                if (write_data[1]) begin
                    cycles_q          <= 32'b0;
                    instret_q         <= 32'b0;
                    l1i_hit_q         <= 32'b0;
                    l1i_miss_q        <= 32'b0;
                    l1d_hit_q         <= 32'b0;
                    l1d_miss_q        <= 32'b0;
                    pim_cycles_q      <= 32'b0;
                    dma_cycles_q      <= 32'b0;
                    gpu_cycles_q      <= 32'b0;
                    l2_hit_base_q     <= l2_hit_cnt;
                    l2_miss_base_q    <= l2_miss_cnt;
                    l2_wb_base_q      <= l2_wb_cnt;
                    dram_hit_base_q   <= dram_row_hit_cnt;
                    dram_miss_base_q  <= dram_row_miss_cnt;
                    dram_conf_base_q  <= dram_row_conflict_cnt;
                    dram_beats_base_q <= dram_axi_beats_cnt;
                    dma_xfer_base_q   <= dma_xfer_cnt;
                    gpu_cmd_base_q    <= gpu_cmd_cnt;
                end
            end

            // MMIO Synchronous Read
            if (cs && read_en) begin
                case (addr[7:0])
                    8'h00: read_data <= cycles_q;
                    8'h04: read_data <= instret_q;
                    8'h08: read_data <= l1i_hit_q;
                    8'h0C: read_data <= l1i_miss_q;
                    8'h10: read_data <= l1d_hit_q;
                    8'h14: read_data <= l1d_miss_q;
                    8'h18: read_data <= l2_hit_cnt - l2_hit_base_q;
                    8'h1C: read_data <= l2_miss_cnt - l2_miss_base_q;
                    8'h20: read_data <= l2_wb_cnt - l2_wb_base_q;
                    8'h24: read_data <= dram_row_hit_cnt - dram_hit_base_q;
                    8'h28: read_data <= dram_row_miss_cnt - dram_miss_base_q;
                    8'h2C: read_data <= dram_row_conflict_cnt - dram_conf_base_q;
                    8'h30: read_data <= dram_axi_beats_cnt - dram_beats_base_q;
                    8'h34: read_data <= pim_cycles_q;
                    8'h38: read_data <= dma_xfer_cnt - dma_xfer_base_q;
                    8'h3C: read_data <= dma_cycles_q;
                    8'h40: read_data <= gpu_cmd_cnt - gpu_cmd_base_q;
                    8'h44: read_data <= gpu_cycles_q;
                    8'h48: read_data <= {31'b0, enable_q};
                    default: read_data <= 32'b0;
                endcase
            end else begin
                read_data <= 32'b0;
            end
        end
    end

endmodule
