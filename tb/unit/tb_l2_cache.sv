// ============================================================================
// File:        tb_l2_cache.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Unit Testbench for Unified 4-Way Write-Back L2 Cache.
//              Verifies hits, misses, 4-way dirty eviction write-backs,
//              sub-word WSTRB writes, and CLEAN_INV range maintenance.
// ============================================================================

`timescale 1ns/1ps

module tb_l2_cache;
    import axi4_pkg::*;

    localparam int NUM_SETS = 16; // Small geometry for fast unit test
    localparam int NUM_WAYS = 4;

    logic clk, rst_n;
    logic     s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_bready;
    axi4_aw_t s_aw;
    axi4_w_t  s_w;
    axi4_b_t  s_b;
    logic     s_arvalid, s_arready, s_rvalid, s_rready;
    axi4_ar_t s_ar;
    axi4_r_t  s_r;

    logic     m_awvalid, m_awready, m_wvalid, m_wready, m_bvalid, m_bready;
    axi4_aw_t m_aw;
    axi4_w_t  m_w;
    axi4_b_t  m_b;
    logic     m_arvalid, m_arready, m_rvalid, m_rready;
    axi4_ar_t m_ar;
    axi4_r_t  m_r;

    logic        maint_req, maint_done;
    logic [1:0]  maint_op;
    logic [31:0] maint_base, maint_len;
    logic [31:0] l2_hit_cnt, l2_miss_cnt, l2_wb_cnt;

    l2_cache #(
        .NUM_SETS(NUM_SETS),
        .NUM_WAYS(NUM_WAYS)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .s_awvalid(s_awvalid), .s_awready(s_awready), .s_aw(s_aw),
        .s_wvalid(s_wvalid),   .s_wready(s_wready),   .s_w(s_w),
        .s_bvalid(s_bvalid),   .s_bready(s_bready),   .s_b(s_b),
        .s_arvalid(s_arvalid), .s_arready(s_arready), .s_ar(s_ar),
        .s_rvalid(s_rvalid),   .s_rready(s_rready),   .s_r(s_r),
        .m_awvalid(m_awvalid), .m_awready(m_awready), .m_aw(m_aw),
        .m_wvalid(m_wvalid),   .m_wready(m_wready),   .m_w(m_w),
        .m_bvalid(m_bvalid),   .m_bready(m_bready),   .m_b(m_b),
        .m_arvalid(m_arvalid), .m_arready(m_arready), .m_ar(m_ar),
        .m_rvalid(m_rvalid),   .m_rready(m_rready),   .m_r(m_r),
        .maint_req(maint_req), .maint_op(maint_op),
        .maint_base(maint_base), .maint_len(maint_len), .maint_done(maint_done),
        .l2_hit_cnt(l2_hit_cnt), .l2_miss_cnt(l2_miss_cnt), .l2_wb_cnt(l2_wb_cnt)
    );

    // Behavioral Backing DRAM (4096 words = 16 KB)
    logic [31:0] dram [0:4095];
    logic        d_wr_busy, d_bvalid_q, d_rd_busy;
    logic [31:0] d_waddr_q, d_raddr_q;
    logic [7:0]  d_rlen_q;

    assign m_awready = !d_wr_busy && !d_bvalid_q;
    assign m_wready  = d_wr_busy;
    assign m_bvalid  = d_bvalid_q;
    assign m_b.id    = 4'd0;
    assign m_b.resp  = AXI_RESP_OKAY;

    assign m_arready = !d_rd_busy;
    assign m_rvalid  = d_rd_busy;
    assign m_r.id    = 4'd0;
    assign m_r.data  = dram[d_raddr_q[13:2]];
    assign m_r.resp  = AXI_RESP_OKAY;
    assign m_r.last  = (d_rlen_q == 8'd0);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            d_wr_busy <= 0; d_bvalid_q <= 0; d_rd_busy <= 0;
            for (int i = 0; i < 4096; i++) dram[i] <= 32'h1000_0000 + i;
        end else begin
            if (m_awvalid && m_awready) begin
                d_wr_busy <= 1; d_waddr_q <= m_aw.addr;
            end
            if (m_wvalid && m_wready) begin
                dram[d_waddr_q[13:2]] <= m_w.data;
                d_waddr_q <= d_waddr_q + 4;
                if (m_w.last) begin d_wr_busy <= 0; d_bvalid_q <= 1; end
            end
            if (m_bvalid && m_bready) d_bvalid_q <= 0;

            if (m_arvalid && m_arready) begin
                d_rd_busy <= 1; d_raddr_q <= m_ar.addr; d_rlen_q <= m_ar.len;
            end else if (m_rvalid && m_rready) begin
                if (d_rlen_q == 0) d_rd_busy <= 0;
                else begin d_rlen_q <= d_rlen_q - 1; d_raddr_q <= d_raddr_q + 4; end
            end
        end
    end

    always #5 clk = ~clk;

    task automatic axi_write_word(input logic [31:0] addr, input logic [31:0] data, input logic [3:0] strb);
        logic aw_hs, w_hs, b_hs;
        @(negedge clk);
        s_awvalid = 1; s_aw = '{id:4'd1, addr:addr, len:8'd0, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        s_wvalid  = 1; s_w  = '{data:data, strb:strb, last:1'b1};
        for (int c = 0; c < 60; c++) begin
            @(posedge clk);
            aw_hs = s_awvalid && s_awready;
            w_hs  = s_wvalid  && s_wready;
            b_hs  = s_bvalid  && s_bready;
            #1;
            if (aw_hs) s_awvalid = 0;
            if (w_hs)  s_wvalid  = 0;
            if (b_hs)  begin
                s_awvalid = 0; s_wvalid = 0;
                return;
            end
        end
        s_awvalid = 0; s_wvalid = 0;
    endtask

    task automatic axi_read_word(input logic [31:0] addr, output logic [31:0] data);
        logic ar_hs, r_hs;
        @(negedge clk);
        s_arvalid = 1; s_ar = '{id:4'd1, addr:addr, len:8'd0, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        data = 32'hDEAD_DEAD;
        for (int c = 0; c < 60; c++) begin
            @(posedge clk);
            ar_hs = s_arvalid && s_arready;
            r_hs  = s_rvalid  && s_rready;
            if (r_hs) data = s_r.data;
            #1;
            if (ar_hs) s_arvalid = 0;
            if (r_hs) begin
                s_arvalid = 0;
                return;
            end
        end
        s_arvalid = 0;
    endtask

    int pass_count = 0;
    int fail_count = 0;
    logic [31:0] rval;

    initial begin
        clk = 0; rst_n = 0;
        s_awvalid = 0; s_wvalid = 0; s_bready = 1; s_aw = '0; s_w = '0;
        s_arvalid = 0; s_rready = 1; s_ar = '0;
        maint_req = 0; maint_op = 0; maint_base = 0; maint_len = 0;
        #25; rst_n = 1;

        // Test 1: Read miss then read hit
        axi_read_word(32'h8000_0000, rval);
        if (rval == 32'h1000_0000 && l2_miss_cnt == 1) begin
            $display("[PASS] Test 1a: Cold read miss refilled 0x10000000"); pass_count++;
        end else begin
            $error("[FAIL] Test 1a: rval=%08h miss=%0d", rval, l2_miss_cnt); fail_count++;
        end

        axi_read_word(32'h8000_0004, rval);
        if (rval == 32'h1000_0001 && l2_hit_cnt == 1) begin
            $display("[PASS] Test 1b: Hit in same line returned 0x10000001"); pass_count++;
        end else begin
            $error("[FAIL] Test 1b: rval=%08h hit=%0d", rval, l2_hit_cnt); fail_count++;
        end

        // Test 2: Sub-word WSTRB write
        axi_write_word(32'h8000_0004, 32'h00AA_0000, 4'b0100);
        axi_read_word(32'h8000_0004, rval);
        if (rval == 32'h10AA_0001) begin
            $display("[PASS] Test 2: Sub-word WSTRB=0100 merged cleanly -> 0x10AA0001"); pass_count++;
        end else begin
            $error("[FAIL] Test 2: expected 0x10AA0001, got %08h", rval); fail_count++;
        end

        // Test 3: 4-way dirty eviction write-back (set 0 = stride 512 bytes = 0x200)
        axi_write_word(32'h8000_0200, 32'hCAFE_0001, 4'hF);
        axi_write_word(32'h8000_0400, 32'hCAFE_0002, 4'hF);
        axi_write_word(32'h8000_0600, 32'hCAFE_0003, 4'hF);
        axi_write_word(32'h8000_0800, 32'hCAFE_0004, 4'hF); // Evicts way 0 (0x8000_0000)!
        if (dram[1] == 32'h10AA_0001 && l2_wb_cnt >= 1) begin
            $display("[PASS] Test 3: 4-way dirty eviction wrote back 0x10AA0001 to DRAM"); pass_count++;
        end else begin
            $error("[FAIL] Test 3: dram[1]=%08h wb=%0d", dram[1], l2_wb_cnt); fail_count++;
        end

        // Test 4: Range CLEAN_INV maintenance pushes dirty 0x8000_0200 to DRAM
        @(negedge clk);
        maint_req = 1; maint_op = 2'd3; maint_base = 32'h8000_0200; maint_len = 32'd32;
        @(negedge clk);
        maint_req = 0;
        for (int c = 0; c < 200; c++) begin
            @(posedge clk);
            if (maint_done) break;
        end
        if (dram[32'h200 >> 2] == 32'hCAFE_0001) begin
            $display("[PASS] Test 4: CLEAN_INV flushed dirty line to DRAM"); pass_count++;
        end else begin
            $error("[FAIL] Test 4: dram[0x80]=%08h", dram[32'h200 >> 2]); fail_count++;
        end

        $display("=== L2 Cache Summary: %0d Passed, %0d Failed ===", pass_count, fail_count);
        if (fail_count > 0) $fatal(1, "TESTBENCH FAILED: %0d error(s)", fail_count);
        $finish;
    end
endmodule
