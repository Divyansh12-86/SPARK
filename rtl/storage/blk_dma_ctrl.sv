// ============================================================================
// File:        blk_dma_ctrl.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: VirtIO-blk-Lite DMA Block Storage Controller (0x6000_0000).
//              - 512 sectors x 512 bytes (256 KB) backing store from INIT_FILE
//              - 16-byte DRAM descriptor ring fetched via AXI4 Master (M2)
//              - 8-beat AXI4 burst transfers (16 bursts per 512-byte sector)
//              - Configurable per-sector seek latency
//              - PLIC Interrupt (blk_dma_irq) on completion + IRQ_ACK
//              - Hardware counters: dma_xfer_cnt, dma_active
// ============================================================================

module blk_dma_ctrl
    import axi4_pkg::*;
#(
    parameter int SECTOR_SIZE = 512,
    parameter int NUM_SECTORS = 512,
    parameter     INIT_FILE   = "sw/xv6/fs.hex",
    parameter int DEFAULT_SEEK = 20
) (
    input  logic        clk,
    input  logic        rst_n,

    // MMIO Slave Interface (0x6000_0000)
    input  logic        cs,
    input  logic        read_en,
    input  logic        write_en,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [15:0] addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] write_data,
    output logic [31:0] read_data,

    // AXI4 Master Interface (M2 on axi4_xbar)
    output logic        m_awvalid,
    input  logic        m_awready,
    output axi4_aw_t    m_aw,
    output logic        m_wvalid,
    input  logic        m_wready,
    output axi4_w_t     m_w,
    input  logic        m_bvalid,
    output logic        m_bready,
    input  axi4_b_t     m_b,

    output logic        m_arvalid,
    input  logic        m_arready,
    output axi4_ar_t    m_ar,
    input  logic        m_rvalid,
    output logic        m_rready,
    input  axi4_r_t     m_r,

    // Doorbell & Interrupt / Coherence Hooks
    output logic        doorbell_pulse,
    input  logic        coh_ready,       // Held 1 when L1D flush complete (or tied 1 in unit TB)
    output logic        blk_dma_irq,
    output logic        dma_active,
    output logic [31:0] dma_xfer_cnt
);

    logic _unused_dma_axi;
    assign _unused_dma_axi = &{1'b0, m_b, m_r.id, m_r.resp};

    localparam int TOTAL_WORDS = (SECTOR_SIZE * NUM_SECTORS) / 4; // 65536 words
    localparam int WORD_ADDR_W = $clog2(TOTAL_WORDS);

    // Backing Disk Store
    logic [31:0] disk_mem [0:TOTAL_WORDS-1];

    initial begin
        for (int i = 0; i < TOTAL_WORDS; i++) disk_mem[i] = 32'b0;
        if (INIT_FILE != "") begin
            $readmemh(INIT_FILE, disk_mem);
        end
    end

    // MMIO Registers
    logic [31:0] ring_base_q;
    logic [31:0] ring_size_q;
    logic [7:0]  tail_q;
    logic [7:0]  head_q;
    logic        irq_pending_q;
    logic        err_q;
    logic [31:0] seek_lat_q;

    typedef enum logic [3:0] {
        ST_IDLE       = 4'd0,
        ST_COH_WAIT   = 4'd1,
        ST_DESC_AR    = 4'd2,
        ST_DESC_R     = 4'd3,
        ST_SEEK       = 4'd4,
        ST_RD_AW      = 4'd5,
        ST_RD_W       = 4'd6,
        ST_RD_B       = 4'd7,
        ST_WR_AR      = 4'd8,
        ST_WR_R       = 4'd9,
        ST_DESC_WB_AW = 4'd10,
        ST_DESC_WB_W  = 4'd11,
        ST_DESC_WB_B  = 4'd12
    } state_t;

    state_t state;

    // Active Descriptor Registers
    logic [31:0] desc_addr_q;
    logic [31:0] desc_lba_q;
    logic [31:0] desc_buf_q;
    logic        desc_is_write_q;
    logic [7:0]  sec_rem_q;
    logic [4:0]  burst_idx_q;   // 0..15 (16 x 8-word bursts = 128 words = 512B)
    logic [2:0]  beat_idx_q;    // 0..7
    logic [31:0] seek_cnt_q;
    logic        desc_err_q;
    logic [31:0] cur_disk_word_q;
    logic [31:0] cur_mem_addr_q;

    wire busy = (state != ST_IDLE);
    assign dma_active  = busy;
    assign blk_dma_irq = irq_pending_q;
    assign doorbell_pulse = cs && write_en && (addr[7:0] == 8'h08);

    // Combinational MMIO Read (compatible with axi4_to_lite 2-cycle hold)
    always_comb begin
        read_data = 32'b0;
        if (cs && read_en) begin
            case (addr[7:0])
                8'h00: read_data = ring_base_q;
                8'h04: read_data = ring_size_q;
                8'h08: read_data = {24'b0, tail_q};
                8'h0C: read_data = {16'b0, head_q, 5'b0, err_q, irq_pending_q, busy};
                8'h10: read_data = 32'b0;
                8'h14: read_data = seek_lat_q;
                default: read_data = 32'b0;
            endcase
        end
    end

    // AXI4 Master Outputs
    assign m_awvalid = (state == ST_RD_AW) || (state == ST_DESC_WB_AW);
    assign m_aw.id   = 4'd2;
    assign m_aw.addr = (state == ST_DESC_WB_AW) ? (desc_addr_q + 32'd12) : cur_mem_addr_q;
    assign m_aw.len  = (state == ST_DESC_WB_AW) ? 8'd0 : 8'd7;
    assign m_aw.size = AXI_SIZE_4B;
    assign m_aw.burst= AXI_BURST_INCR;

    assign m_wvalid  = (state == ST_RD_W) || (state == ST_DESC_WB_W);
    assign m_w.data  = (state == ST_DESC_WB_W)
                     ? (desc_err_q ? 32'h0000_00FF : 32'h0000_0001)
                     : disk_mem[cur_disk_word_q[WORD_ADDR_W-1:0]];
    assign m_w.strb  = 4'hF;
    assign m_w.last  = (state == ST_DESC_WB_W) ? 1'b1 : (beat_idx_q == 3'd7);
    assign m_bready  = (state == ST_RD_B) || (state == ST_DESC_WB_B);

    assign m_arvalid = (state == ST_DESC_AR) || (state == ST_WR_AR);
    assign m_ar.id   = 4'd2;
    assign m_ar.addr = (state == ST_DESC_AR) ? desc_addr_q : cur_mem_addr_q;
    assign m_ar.len  = (state == ST_DESC_AR) ? 8'd3 : 8'd7;
    assign m_ar.size = AXI_SIZE_4B;
    assign m_ar.burst= AXI_BURST_INCR;
    assign m_rready  = (state == ST_DESC_R) || (state == ST_WR_R);

    wire [7:0] next_head = (ring_size_q != 0 && ((int'(head_q) + 1) >= int'(ring_size_q))) ? 8'd0 : (head_q + 8'd1);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state           <= ST_IDLE;
            ring_base_q     <= 32'b0;
            ring_size_q     <= 32'd16;
            tail_q          <= 8'd0;
            head_q          <= 8'd0;
            irq_pending_q   <= 1'b0;
            err_q           <= 1'b0;
            seek_lat_q      <= 32'(DEFAULT_SEEK);
            desc_addr_q     <= 32'b0;
            desc_lba_q      <= 32'b0;
            desc_buf_q      <= 32'b0;
            desc_is_write_q <= 1'b0;
            sec_rem_q       <= 8'd0;
            burst_idx_q     <= 5'd0;
            beat_idx_q      <= 3'd0;
            seek_cnt_q      <= 32'b0;
            desc_err_q      <= 1'b0;
            cur_disk_word_q <= 32'b0;
            cur_mem_addr_q  <= 32'b0;
            dma_xfer_cnt    <= 32'b0;
        end else begin
            // MMIO Register Writes
            if (cs && write_en) begin
                case (addr[7:0])
                    8'h00: ring_base_q <= write_data;
                    8'h04: ring_size_q <= (write_data != 0) ? write_data : 32'd16;
                    8'h08: tail_q      <= write_data[7:0];
                    8'h10: begin
                        irq_pending_q <= 1'b0;
                        err_q         <= 1'b0;
                    end
                    8'h14: seek_lat_q  <= write_data;
                    default: ;
                endcase
            end

            case (state)
                ST_IDLE: begin
                    if (tail_q != head_q) begin
                        desc_addr_q <= ring_base_q + {20'b0, head_q, 4'b0};
                        state       <= coh_ready ? ST_DESC_AR : ST_COH_WAIT;
                    end
                end

                ST_COH_WAIT: begin
                    if (coh_ready) begin
                        state <= ST_DESC_AR;
                    end
                end

                ST_DESC_AR: begin
                    if (m_arready) begin
                        beat_idx_q <= 3'd0;
                        desc_err_q <= 1'b0;
                        state      <= ST_DESC_R;
                    end
                end

                ST_DESC_R: begin
                    if (m_rvalid) begin
                        case (beat_idx_q[1:0])
                            2'd0: desc_lba_q <= m_r.data;
                            2'd1: desc_buf_q <= m_r.data;
                            2'd2: begin
                                desc_is_write_q <= m_r.data[0];
                                sec_rem_q       <= (m_r.data[15:8] == 8'd0) ? 8'd1 : m_r.data[15:8];
                            end
                            default: ;
                        endcase
                        if (m_r.last || (beat_idx_q == 3'd3)) begin
                            if (desc_lba_q >= NUM_SECTORS) begin
                                desc_err_q <= 1'b1;
                                err_q      <= 1'b1;
                                state      <= ST_DESC_WB_AW;
                            end else begin
                                cur_disk_word_q <= desc_lba_q << 7; // 128 words/sector
                                cur_mem_addr_q  <= desc_buf_q;
                                burst_idx_q     <= 5'd0;
                                seek_cnt_q      <= seek_lat_q;
                                state           <= ST_SEEK;
                            end
                        end else begin
                            beat_idx_q <= beat_idx_q + 3'd1;
                        end
                    end
                end

                ST_SEEK: begin
                    if (seek_cnt_q == 32'd0) begin
                        beat_idx_q <= 3'd0;
                        state      <= desc_is_write_q ? ST_WR_AR : ST_RD_AW;
                    end else begin
                        seek_cnt_q <= seek_cnt_q - 32'd1;
                    end
                end

                // --- Disk -> DRAM (READ) ---
                ST_RD_AW: begin
                    if (m_awready) begin
                        beat_idx_q <= 3'd0;
                        state      <= ST_RD_W;
                    end
                end

                ST_RD_W: begin
                    if (m_wready) begin
                        cur_disk_word_q <= cur_disk_word_q + 32'd1;
                        if (beat_idx_q == 3'd7) begin
                            state <= ST_RD_B;
                        end else begin
                            beat_idx_q <= beat_idx_q + 3'd1;
                        end
                    end
                end

                ST_RD_B: begin
                    if (m_bvalid) begin
                        cur_mem_addr_q <= cur_mem_addr_q + 32'd32;
                        if (burst_idx_q == 5'd15) begin
                            burst_idx_q  <= 5'd0;
                            dma_xfer_cnt <= dma_xfer_cnt + 32'd1; // Per-sector count (512B/sector)
                            if (sec_rem_q <= 8'd1) begin
                                state <= ST_DESC_WB_AW;
                            end else begin
                                sec_rem_q  <= sec_rem_q - 8'd1;
                                seek_cnt_q <= seek_lat_q;
                                state      <= ST_SEEK;
                            end
                        end else begin
                            burst_idx_q <= burst_idx_q + 5'd1;
                            state       <= ST_RD_AW;
                        end
                    end
                end

                // --- DRAM -> Disk (WRITE) ---
                ST_WR_AR: begin
                    if (m_arready) begin
                        beat_idx_q <= 3'd0;
                        state      <= ST_WR_R;
                    end
                end

                ST_WR_R: begin
                    if (m_rvalid) begin
                        disk_mem[cur_disk_word_q[WORD_ADDR_W-1:0]] <= m_r.data;
                        cur_disk_word_q <= cur_disk_word_q + 32'd1;
                        if (m_r.last || (beat_idx_q == 3'd7)) begin
                            cur_mem_addr_q <= cur_mem_addr_q + 32'd32;
                            if (burst_idx_q == 5'd15) begin
                                burst_idx_q  <= 5'd0;
                                dma_xfer_cnt <= dma_xfer_cnt + 32'd1; // Per-sector count (512B/sector)
                                if (sec_rem_q <= 8'd1) begin
                                    state <= ST_DESC_WB_AW;
                                end else begin
                                    sec_rem_q  <= sec_rem_q - 8'd1;
                                    seek_cnt_q <= seek_lat_q;
                                    state      <= ST_SEEK;
                                end
                            end else begin
                                burst_idx_q <= burst_idx_q + 5'd1;
                                state       <= ST_WR_AR;
                            end
                        end else begin
                            beat_idx_q <= beat_idx_q + 3'd1;
                        end
                    end
                end

                // --- Descriptor Status Writeback ---
                ST_DESC_WB_AW: begin
                    if (m_awready) begin
                        state <= ST_DESC_WB_W;
                    end
                end

                ST_DESC_WB_W: begin
                    if (m_wready) begin
                        state <= ST_DESC_WB_B;
                    end
                end

                ST_DESC_WB_B: begin
                    if (m_bvalid) begin
                        head_q        <= next_head;
                        irq_pending_q <= 1'b1;
                        state         <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
