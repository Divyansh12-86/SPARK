// ============================================================================
// File:        l2_cache.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Unified 4-Way Set-Associative Write-Back, Write-Allocate L2 Cache.
//              Default: 32 KB (256 sets x 4 ways x 32-byte lines).
//              - AXI4 Slave Port (from axi4_xbar S0)
//              - AXI4 Master Port (to dram_ctrl_model)
//              - Coherence Maintenance Port (CLEAN / INV / CLEAN_INV range)
//              - Hardware Counters (l2_hit_cnt, l2_miss_cnt, l2_wb_cnt)
// ============================================================================

module l2_cache
    import axi4_pkg::*;
#(
    parameter int NUM_SETS = 256,
    parameter int NUM_WAYS = 4
) (
    input  logic        clk,
    input  logic        rst_n,

    // AXI4 Slave Interface (CPU / XBar -> L2)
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

    // AXI4 Master Interface (L2 -> DRAM)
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

    // Coherence Maintenance Port
    input  logic        maint_req,
    input  logic [1:0]  maint_op,    // 1=CLEAN, 2=INV, 3=CLEAN_INV
    input  logic [31:0] maint_base,
    input  logic [31:0] maint_len,   // bytes
    output logic        maint_done,

    // Hardware Performance Counters
    output logic [31:0] l2_hit_cnt,
    output logic [31:0] l2_miss_cnt,
    output logic [31:0] l2_wb_cnt
);

    logic _unused_l2_axi;
    assign _unused_l2_axi = &{1'b0, s_aw.size, s_aw.burst, s_ar.size, s_ar.burst, m_b, m_r.id, m_r.resp};

    localparam int SET_W = $clog2(NUM_SETS);
    localparam int TAG_W = 32 - SET_W - 5;
    localparam int WAY_W = $clog2(NUM_WAYS);

    typedef enum logic [3:0] {
        ST_IDLE        = 4'd0,
        ST_WR_BEAT     = 4'd1,
        ST_WR_RESP     = 4'd2,
        ST_RD_BEAT     = 4'd3,
        ST_DRAM_WB_AW  = 4'd4,
        ST_DRAM_WB_W   = 4'd5,
        ST_DRAM_WB_B   = 4'd6,
        ST_DRAM_RD_AR  = 4'd7,
        ST_DRAM_RD_R   = 4'd8,
        ST_MAINT_SCAN  = 4'd9,
        ST_MAINT_WB_AW = 4'd10,
        ST_MAINT_WB_W  = 4'd11,
        ST_MAINT_WB_B  = 4'd12,
        ST_MAINT_DONE  = 4'd13
    } state_t;

    state_t state;

    // Metadata & Arrays
    logic [NUM_SETS-1:0][NUM_WAYS-1:0] valid_arr;
    logic [NUM_SETS-1:0][NUM_WAYS-1:0] dirty_arr;
    logic [NUM_SETS-1:0][WAY_W-1:0]    rr_repl_ptr;
    logic [TAG_W-1:0]    tag_arr     [0:NUM_WAYS-1][0:NUM_SETS-1];
    logic [31:0]         data_arr    [0:NUM_WAYS-1][0:NUM_SETS*8-1];

    // Active AXI4 Transaction Registers
    logic [AXI_ID_W-1:0] id_q;
    logic [31:0]         addr_q;
    logic [7:0]          beats_rem_q;
    logic                is_write_q;
    logic                miss_counted_q;
    logic [WAY_W-1:0]    victim_way_q;
    logic [31:0]         wb_addr_q;
    logic [2:0]          burst_cnt_q;

    // Maintenance Registers
    logic [1:0]          maint_op_q;
    logic [31:0]         maint_base_q;
    logic [31:0]         maint_end_q;
    logic [SET_W-1:0]    scan_set_q;
    logic [WAY_W-1:0]    scan_way_q;

    // Address Breakdown for active addr_q
    wire [SET_W-1:0] cur_set  = addr_q[SET_W+4 : 5];
    wire [TAG_W-1:0] cur_tag  = addr_q[31 : SET_W+5];
    wire [2:0]       cur_word = addr_q[4:2];

    // Hit detection
    logic [NUM_WAYS-1:0] way_hit;
    logic                any_hit;
    logic [WAY_W-1:0]    hit_way;
    logic [31:0]         hit_word;

    always_comb begin
        way_hit  = '0;
        hit_way  = '0;
        hit_word = 32'b0;
        for (int w = 0; w < NUM_WAYS; w++) begin
            if (valid_arr[cur_set][w] && (tag_arr[w][cur_set] == cur_tag)) begin
                way_hit[w] = 1'b1;
                hit_way    = WAY_W'(w);
                hit_word   = data_arr[w][{cur_set, cur_word}];
            end
        end
        any_hit = |way_hit;
    end

    // Slave AXI4 Handshake
    assign s_awready = (state == ST_IDLE) && !maint_req;
    assign s_arready = (state == ST_IDLE) && !maint_req && !s_awvalid;
    assign s_wready  = (state == ST_WR_BEAT) && any_hit;
    assign s_bvalid  = (state == ST_WR_RESP);
    assign s_b.id    = id_q;
    assign s_b.resp  = AXI_RESP_OKAY;

    assign s_rvalid  = (state == ST_RD_BEAT) && any_hit;
    assign s_r.id    = id_q;
    assign s_r.data  = hit_word;
    assign s_r.resp  = AXI_RESP_OKAY;
    assign s_r.last  = (beats_rem_q == 8'd0);

    // Master AXI4 Handshake (to DRAM)
    assign m_awvalid = (state == ST_DRAM_WB_AW) || (state == ST_MAINT_WB_AW);
    assign m_aw.id   = 4'd0;
    assign m_aw.addr = wb_addr_q;
    assign m_aw.len  = 8'd7;
    assign m_aw.size = AXI_SIZE_4B;
    assign m_aw.burst= AXI_BURST_INCR;

    assign m_wvalid  = (state == ST_DRAM_WB_W) || (state == ST_MAINT_WB_W);
    assign m_w.data  = (state == ST_MAINT_WB_W)
                     ? data_arr[scan_way_q][{scan_set_q, burst_cnt_q}]
                     : data_arr[victim_way_q][{cur_set, burst_cnt_q}];
    assign m_w.strb  = 4'hF;
    assign m_w.last  = (burst_cnt_q == 3'd7);
    assign m_bready  = (state == ST_DRAM_WB_B) || (state == ST_MAINT_WB_B);

    assign m_arvalid = (state == ST_DRAM_RD_AR);
    assign m_ar.id   = 4'd0;
    assign m_ar.addr = {cur_tag, cur_set, 5'b0};
    assign m_ar.len  = 8'd7;
    assign m_ar.size = AXI_SIZE_4B;
    assign m_ar.burst= AXI_BURST_INCR;
    assign m_rready  = (state == ST_DRAM_RD_R);

    assign maint_done = (state == ST_MAINT_DONE);

    function automatic logic [31:0] apply_wstrb(
        input logic [31:0] old_val,
        input logic [31:0] new_val,
        input logic [3:0]  strb
    );
        logic [31:0] res;
        res = old_val;
        if (strb[0]) res[ 7: 0] = new_val[ 7: 0];
        if (strb[1]) res[15: 8] = new_val[15: 8];
        if (strb[2]) res[23:16] = new_val[23:16];
        if (strb[3]) res[31:24] = new_val[31:24];
        return res;
    endfunction

    // Range overlap helper for maintenance
    wire [31:0] scan_line_start = {tag_arr[scan_way_q][scan_set_q], scan_set_q, 5'b0};
    wire [31:0] scan_line_end   = scan_line_start + 32'd32;
    wire        scan_overlaps   = (maint_end_q == maint_base_q)
                                || ((scan_line_end > maint_base_q) && (scan_line_start < maint_end_q));

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state          <= ST_IDLE;
            id_q           <= '0;
            addr_q         <= 32'b0;
            beats_rem_q    <= 8'd0;
            is_write_q     <= 1'b0;
            miss_counted_q <= 1'b0;
            victim_way_q   <= '0;
            wb_addr_q      <= 32'b0;
            burst_cnt_q    <= 3'd0;
            maint_op_q     <= 2'd0;
            maint_base_q   <= 32'b0;
            maint_end_q    <= 32'b0;
            scan_set_q     <= '0;
            scan_way_q     <= '0;
            l2_hit_cnt     <= 32'b0;
            l2_miss_cnt    <= 32'b0;
            l2_wb_cnt      <= 32'b0;
            valid_arr      <= '0;
            dirty_arr      <= '0;
            rr_repl_ptr    <= '0;
        end else begin
            case (state)
                ST_IDLE: begin
                    miss_counted_q <= 1'b0;
                    if (maint_req) begin
                        maint_op_q   <= maint_op;
                        maint_base_q <= maint_base;
                        maint_end_q  <= maint_base + maint_len;
                        scan_set_q   <= '0;
                        scan_way_q   <= '0;
                        state        <= ST_MAINT_SCAN;
                    end else if (s_awvalid) begin
                        id_q        <= s_aw.id;
                        addr_q      <= s_aw.addr;
                        beats_rem_q <= s_aw.len;
                        is_write_q  <= 1'b1;
                        state       <= ST_WR_BEAT;
                    end else if (s_arvalid) begin
                        id_q        <= s_ar.id;
                        addr_q      <= s_ar.addr;
                        beats_rem_q <= s_ar.len;
                        is_write_q  <= 1'b0;
                        state       <= ST_RD_BEAT;
                    end
                end

                ST_WR_BEAT: begin
                    if (any_hit) begin
                        if (s_wvalid) begin
                            if (!miss_counted_q) begin
                                l2_hit_cnt <= l2_hit_cnt + 32'd1;
                            end
                            miss_counted_q <= 1'b0;
                            data_arr[hit_way][{cur_set, cur_word}] <=
                                apply_wstrb(hit_word, s_w.data, s_w.strb);
                            dirty_arr[cur_set][hit_way] <= 1'b1;
                            addr_q <= addr_q + 32'd4;
                            if (s_w.last || (beats_rem_q == 8'd0)) begin
                                state <= ST_WR_RESP;
                            end else begin
                                beats_rem_q <= beats_rem_q - 8'd1;
                            end
                        end
                    end else begin
                        // Cache Miss: select victim way
                        logic [WAY_W-1:0] vway;
                        vway = rr_repl_ptr[cur_set];
                        for (int w = 0; w < NUM_WAYS; w++) begin
                            if (!valid_arr[cur_set][w]) begin
                                vway = WAY_W'(w);
                                break;
                            end
                        end
                        victim_way_q   <= vway;
                        l2_miss_cnt    <= l2_miss_cnt + 32'd1;
                        miss_counted_q <= 1'b1;
                        burst_cnt_q    <= 3'd0;
                        if (valid_arr[cur_set][vway] && dirty_arr[cur_set][vway]) begin
                            wb_addr_q <= {tag_arr[vway][cur_set], cur_set, 5'b0};
                            l2_wb_cnt <= l2_wb_cnt + 32'd1;
                            state     <= ST_DRAM_WB_AW;
                        end else begin
                            state     <= ST_DRAM_RD_AR;
                        end
                    end
                end

                ST_WR_RESP: begin
                    if (s_bready) begin
                        state <= ST_IDLE;
                    end
                end

                ST_RD_BEAT: begin
                    if (any_hit) begin
                        if (s_rready) begin
                            if (!miss_counted_q) begin
                                l2_hit_cnt <= l2_hit_cnt + 32'd1;
                            end
                            miss_counted_q <= 1'b0;
                            if (beats_rem_q == 8'd0) begin
                                state <= ST_IDLE;
                            end else begin
                                addr_q      <= addr_q + 32'd4;
                                beats_rem_q <= beats_rem_q - 8'd1;
                            end
                        end
                    end else begin
                        logic [WAY_W-1:0] vway;
                        vway = rr_repl_ptr[cur_set];
                        for (int w = 0; w < NUM_WAYS; w++) begin
                            if (!valid_arr[cur_set][w]) begin
                                vway = WAY_W'(w);
                                break;
                            end
                        end
                        victim_way_q   <= vway;
                        l2_miss_cnt    <= l2_miss_cnt + 32'd1;
                        miss_counted_q <= 1'b1;
                        burst_cnt_q    <= 3'd0;
                        if (valid_arr[cur_set][vway] && dirty_arr[cur_set][vway]) begin
                            wb_addr_q <= {tag_arr[vway][cur_set], cur_set, 5'b0};
                            l2_wb_cnt <= l2_wb_cnt + 32'd1;
                            state     <= ST_DRAM_WB_AW;
                        end else begin
                            state     <= ST_DRAM_RD_AR;
                        end
                    end
                end

                ST_DRAM_WB_AW: begin
                    if (m_awready) begin
                        burst_cnt_q <= 3'd0;
                        state       <= ST_DRAM_WB_W;
                    end
                end

                ST_DRAM_WB_W: begin
                    if (m_wready) begin
                        if (burst_cnt_q == 3'd7) begin
                            state <= ST_DRAM_WB_B;
                        end else begin
                            burst_cnt_q <= burst_cnt_q + 3'd1;
                        end
                    end
                end

                ST_DRAM_WB_B: begin
                    if (m_bvalid) begin
                        dirty_arr[cur_set][victim_way_q] <= 1'b0;
                        state <= ST_DRAM_RD_AR;
                    end
                end

                ST_DRAM_RD_AR: begin
                    if (m_arready) begin
                        burst_cnt_q <= 3'd0;
                        state       <= ST_DRAM_RD_R;
                    end
                end

                ST_DRAM_RD_R: begin
                    if (m_rvalid) begin
                        data_arr[victim_way_q][{cur_set, burst_cnt_q}] <= m_r.data;
                        if (m_r.last || (burst_cnt_q == 3'd7)) begin
                            valid_arr[cur_set][victim_way_q] <= 1'b1;
                            dirty_arr[cur_set][victim_way_q] <= 1'b0;
                            tag_arr[victim_way_q][cur_set]   <= cur_tag;
                            rr_repl_ptr[cur_set]             <= rr_repl_ptr[cur_set] + 1;
                            state <= is_write_q ? ST_WR_BEAT : ST_RD_BEAT;
                        end else begin
                            burst_cnt_q <= burst_cnt_q + 3'd1;
                        end
                    end
                end

                ST_MAINT_SCAN: begin
                    if (valid_arr[scan_set_q][scan_way_q] && scan_overlaps) begin
                        if ((maint_op_q == 2'd1 || maint_op_q == 2'd3) && dirty_arr[scan_set_q][scan_way_q]) begin
                            wb_addr_q   <= scan_line_start;
                            burst_cnt_q <= 3'd0;
                            l2_wb_cnt   <= l2_wb_cnt + 32'd1;
                            state       <= ST_MAINT_WB_AW;
                        end else begin
                            if (maint_op_q == 2'd2 || maint_op_q == 2'd3) begin
                                valid_arr[scan_set_q][scan_way_q] <= 1'b0;
                                dirty_arr[scan_set_q][scan_way_q] <= 1'b0;
                            end
                            // Advance scan cursor
                            if (int'(scan_way_q) == NUM_WAYS - 1) begin
                                scan_way_q <= '0;
                                if (int'(scan_set_q) == NUM_SETS - 1) state <= ST_MAINT_DONE;
                                else scan_set_q <= scan_set_q + 1;
                            end else begin
                                scan_way_q <= scan_way_q + 1;
                            end
                        end
                    end else begin
                        if (int'(scan_way_q) == NUM_WAYS - 1) begin
                            scan_way_q <= '0;
                            if (int'(scan_set_q) == NUM_SETS - 1) state <= ST_MAINT_DONE;
                            else scan_set_q <= scan_set_q + 1;
                        end else begin
                            scan_way_q <= scan_way_q + 1;
                        end
                    end
                end

                ST_MAINT_WB_AW: begin
                    if (m_awready) begin
                        burst_cnt_q <= 3'd0;
                        state       <= ST_MAINT_WB_W;
                    end
                end

                ST_MAINT_WB_W: begin
                    if (m_wready) begin
                        if (burst_cnt_q == 3'd7) begin
                            state <= ST_MAINT_WB_B;
                        end else begin
                            burst_cnt_q <= burst_cnt_q + 3'd1;
                        end
                    end
                end

                ST_MAINT_WB_B: begin
                    if (m_bvalid) begin
                        dirty_arr[scan_set_q][scan_way_q] <= 1'b0;
                        if (maint_op_q == 2'd3) begin
                            valid_arr[scan_set_q][scan_way_q] <= 1'b0;
                        end
                        if (int'(scan_way_q) == NUM_WAYS - 1) begin
                            scan_way_q <= '0;
                            if (int'(scan_set_q) == NUM_SETS - 1) state <= ST_MAINT_DONE;
                            else begin
                                scan_set_q <= scan_set_q + 1;
                                state      <= ST_MAINT_SCAN;
                            end
                        end else begin
                            scan_way_q <= scan_way_q + 1;
                            state      <= ST_MAINT_SCAN;
                        end
                    end
                end

                ST_MAINT_DONE: begin
                    state <= ST_IDLE;
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
