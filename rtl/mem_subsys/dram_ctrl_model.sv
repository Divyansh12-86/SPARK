// ============================================================================
// File:        dram_ctrl_model.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Cycle-Accurate 4-Bank Open-Page DDR DRAM Controller Model.
//              - 4 Banks x 1 KB Row Buffer per bank (addr[11:10] = bank, [31:12] = row)
//              - Row-Buffer Hit:      T_CAS (10) cycles + 1 cycle/beat
//              - Row-Buffer Miss:     T_RCD + T_CAS (20) cycles + 1 cycle/beat
//              - Row-Buffer Conflict: T_RP + T_RCD + T_CAS (30) cycles + 1 cycle/beat
//              - Periodic Refresh:    T_RFC (12) cycles every T_REFI (780) cycles
//              - Near-Memory 256-bit (8-word) Wide Row Port for Coherent PIM
//              - Hardware Counters: row_hit, row_miss, row_conflict, refresh, axi_beats
// ============================================================================

module dram_ctrl_model
    import axi4_pkg::*;
#(
    parameter int    DEPTH          = 65536, // 64K 32-bit words = 256 KB default
    parameter        INIT_FILE      = "",
    parameter int    T_CAS          = 10,
    parameter int    T_RCD          = 10,
    parameter int    T_RP           = 10,
    parameter bit    ENABLE_REFRESH = 1'b1,
    parameter int    T_REFI         = 780,
    parameter int    T_RFC          = 12
) (
    input  logic        clk,
    input  logic        rst_n,

    // AXI4 Slave Interface (from L2 Cache)
    input  logic        s_awvalid,
    output logic        s_awready,
    input  axi4_aw_t    s_aw,
    input  logic        s_wvalid,
    output logic        s_wready,
    input  axi4_w_t     s_w,
    output logic        s_bvalid,
    input  logic        s_bready,
    output axi4_b_t     s_b,

    input  logic        s_arvalid,
    output logic        s_arready,
    input  axi4_ar_t    s_ar,
    output logic        s_rvalid,
    input  logic        s_rready,
    output axi4_r_t     s_r,

    // Internal Near-Memory 256-bit Wide Row-Buffer Port (for PIM)
    input  logic              pim_req,
    input  logic              pim_we,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]       pim_addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [7:0][31:0]  pim_wdata,
    output logic [7:0][31:0]  pim_rdata,
    output logic              pim_ready,

    // Hardware Performance Counters
    output logic [31:0] dram_row_hit_cnt,
    output logic [31:0] dram_row_miss_cnt,
    output logic [31:0] dram_row_conflict_cnt,
    output logic [31:0] dram_refresh_cnt,
    output logic [31:0] dram_axi_beats_cnt
);

    logic _unused_dram_axi;
    assign _unused_dram_axi = &{1'b0, s_aw.size, s_aw.burst, s_ar.size, s_ar.burst};

    localparam int ADDR_BITS = $clog2(DEPTH);

    // Backing Store (32-bit words; preloaded with INIT_FILE if specified)
    logic [31:0] mem [0:DEPTH-1];

    initial begin
        for (int i = 0; i < DEPTH; i++) mem[i] = 32'b0;
        if (INIT_FILE != "") begin
            $readmemh(INIT_FILE, mem);
        end
    end

    typedef enum logic [2:0] {
        ST_IDLE     = 3'd0,
        ST_TIMING   = 3'd1,
        ST_RD_DATA  = 3'd2,
        ST_WR_DATA  = 3'd3,
        ST_WR_RESP  = 3'd4,
        ST_REFRESH  = 3'd5
    } state_t;

    state_t state;

    // 4-Bank Open-Page Tracker
    logic [3:0]  bank_open;
    logic [19:0] bank_row [0:3];

    // Refresh Timer
    logic [31:0] refi_cnt;
    logic        refresh_pending;

    // Active AXI4 Transaction State
    logic [AXI_ID_W-1:0] id_q;
    logic [31:0]         addr_q;
    logic [7:0]          beats_rem_q;
    logic                is_write_q;
    logic [15:0]         wait_cnt_q;

    // Address Decode Helpers
    wire [1:0]  aw_bank = s_aw.addr[11:10];
    wire [19:0] aw_row  = s_aw.addr[31:12];
    wire [1:0]  ar_bank = s_ar.addr[11:10];
    wire [19:0] ar_row  = s_ar.addr[31:12];

    wire [ADDR_BITS-1:0] axi_word_idx = addr_q[ADDR_BITS+1:2];
    wire [ADDR_BITS-1:0] pim_base_idx = {pim_addr[ADDR_BITS+1:5], 3'b000};

    // AXI4 Handshake
    assign s_awready = (state == ST_IDLE) && !refresh_pending;
    assign s_arready = (state == ST_IDLE) && !refresh_pending && !s_awvalid;
    assign s_wready  = (state == ST_WR_DATA);
    assign s_bvalid  = (state == ST_WR_RESP);
    assign s_b.id    = id_q;
    assign s_b.resp  = AXI_RESP_OKAY;

    assign s_rvalid  = (state == ST_RD_DATA);
    assign s_r.id    = id_q;
    assign s_r.data  = mem[axi_word_idx];
    assign s_r.resp  = AXI_RESP_OKAY;
    assign s_r.last  = (beats_rem_q == 8'd0);

    // Near-Memory PIM Wide Row Port (1-cycle when DRAM controller is IDLE & not refreshing)
    logic pim_ack_q;
    assign pim_ready = pim_ack_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pim_ack_q <= 1'b0;
            pim_rdata <= '0;
        end else begin
            pim_ack_q <= 1'b0;
            if (pim_req && !pim_ack_q && (state == ST_IDLE) && !refresh_pending && !s_awvalid && !s_arvalid) begin
                pim_ack_q <= 1'b1;
                if (pim_we) begin
                    for (int i = 0; i < 8; i++) begin
                        mem[pim_base_idx + ADDR_BITS'(i)] <= pim_wdata[i];
                    end
                end else begin
                    for (int i = 0; i < 8; i++) begin
                        pim_rdata[i] <= mem[pim_base_idx + ADDR_BITS'(i)];
                    end
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state                 <= ST_IDLE;
            bank_open             <= 4'b0;
            for (int b = 0; b < 4; b++) bank_row[b] <= 20'b0;
            refi_cnt              <= 32'b0;
            refresh_pending       <= 1'b0;
            id_q                  <= '0;
            addr_q                <= 32'b0;
            beats_rem_q           <= 8'd0;
            is_write_q            <= 1'b0;
            wait_cnt_q            <= 16'd0;
            dram_row_hit_cnt      <= 32'b0;
            dram_row_miss_cnt     <= 32'b0;
            dram_row_conflict_cnt <= 32'b0;
            dram_refresh_cnt      <= 32'b0;
            dram_axi_beats_cnt    <= 32'b0;
        end else begin
            // Periodic Refresh Counter
            if (ENABLE_REFRESH) begin
                if (refi_cnt >= T_REFI - 1) begin
                    refi_cnt        <= 32'b0;
                    refresh_pending <= 1'b1;
                end else begin
                    refi_cnt <= refi_cnt + 32'd1;
                end
            end

            case (state)
                ST_IDLE: begin
                    if (refresh_pending) begin
                        refresh_pending  <= 1'b0;
                        bank_open        <= 4'b0; // All-bank precharge on refresh
                        dram_refresh_cnt <= dram_refresh_cnt + 32'd1;
                        wait_cnt_q       <= 16'(T_RFC > 1 ? T_RFC - 1 : 0);
                        state            <= ST_REFRESH;
                    end else if (s_awvalid) begin
                        id_q        <= s_aw.id;
                        addr_q      <= s_aw.addr;
                        beats_rem_q <= s_aw.len;
                        is_write_q  <= 1'b1;
                        if (!bank_open[aw_bank]) begin
                            dram_row_miss_cnt <= dram_row_miss_cnt + 32'd1;
                            bank_open[aw_bank]<= 1'b1;
                            bank_row[aw_bank] <= aw_row;
                            wait_cnt_q        <= 16'(T_RCD + T_CAS - 1);
                        end else if (bank_row[aw_bank] != aw_row) begin
                            dram_row_conflict_cnt <= dram_row_conflict_cnt + 32'd1;
                            bank_row[aw_bank]     <= aw_row;
                            wait_cnt_q            <= 16'(T_RP + T_RCD + T_CAS - 1);
                        end else begin
                            dram_row_hit_cnt <= dram_row_hit_cnt + 32'd1;
                            wait_cnt_q       <= 16'(T_CAS - 1);
                        end
                        state <= ST_TIMING;
                    end else if (s_arvalid) begin
                        id_q        <= s_ar.id;
                        addr_q      <= s_ar.addr;
                        beats_rem_q <= s_ar.len;
                        is_write_q  <= 1'b0;
                        if (!bank_open[ar_bank]) begin
                            dram_row_miss_cnt <= dram_row_miss_cnt + 32'd1;
                            bank_open[ar_bank]<= 1'b1;
                            bank_row[ar_bank] <= ar_row;
                            wait_cnt_q        <= 16'(T_RCD + T_CAS - 1);
                        end else if (bank_row[ar_bank] != ar_row) begin
                            dram_row_conflict_cnt <= dram_row_conflict_cnt + 32'd1;
                            bank_row[ar_bank]     <= ar_row;
                            wait_cnt_q            <= 16'(T_RP + T_RCD + T_CAS - 1);
                        end else begin
                            dram_row_hit_cnt <= dram_row_hit_cnt + 32'd1;
                            wait_cnt_q       <= 16'(T_CAS - 1);
                        end
                        state <= ST_TIMING;
                    end
                end

                ST_TIMING: begin
                    if (wait_cnt_q == 16'd0) begin
                        state <= is_write_q ? ST_WR_DATA : ST_RD_DATA;
                    end else begin
                        wait_cnt_q <= wait_cnt_q - 16'd1;
                    end
                end

                ST_RD_DATA: begin
                    if (s_rready) begin
                        dram_axi_beats_cnt <= dram_axi_beats_cnt + 32'd1;
                        if (beats_rem_q == 8'd0) begin
                            state <= ST_IDLE;
                        end else begin
                            beats_rem_q <= beats_rem_q - 8'd1;
                            addr_q      <= addr_q + 32'd4;
                        end
                    end
                end

                ST_WR_DATA: begin
                    if (s_wvalid) begin
                        logic [31:0] cur_w;
                        cur_w = mem[axi_word_idx];
                        if (s_w.strb[0]) cur_w[ 7: 0] = s_w.data[ 7: 0];
                        if (s_w.strb[1]) cur_w[15: 8] = s_w.data[15: 8];
                        if (s_w.strb[2]) cur_w[23:16] = s_w.data[23:16];
                        if (s_w.strb[3]) cur_w[31:24] = s_w.data[31:24];
                        mem[axi_word_idx]  <= cur_w;
                        dram_axi_beats_cnt <= dram_axi_beats_cnt + 32'd1;
                        addr_q             <= addr_q + 32'd4;
                        if (s_w.last || (beats_rem_q == 8'd0)) begin
                            state <= ST_WR_RESP;
                        end else begin
                            beats_rem_q <= beats_rem_q - 8'd1;
                        end
                    end
                end

                ST_WR_RESP: begin
                    if (s_bready) begin
                        state <= ST_IDLE;
                    end
                end

                ST_REFRESH: begin
                    if (wait_cnt_q == 16'd0) begin
                        state <= ST_IDLE;
                    end else begin
                        wait_cnt_q <= wait_cnt_q - 16'd1;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
