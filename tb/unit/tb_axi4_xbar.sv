// ============================================================================
// File:        tb_axi4_xbar.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Unit Testbench for Multi-Master AXI4 Crossbar + AXI4-Lite Bridge.
//              Verifies concurrent M0+M1 bursts, round-robin arbitration,
//              MMIO routing to S1 (axi4_to_lite), and backpressure handling.
// ============================================================================

`timescale 1ns/1ps

module tb_axi4_xbar;
    import axi4_pkg::*;

    localparam int NUM_MASTERS = 4;
    localparam int NUM_SLAVES  = 2;

    logic clk;
    logic rst_n;

    logic     [NUM_MASTERS-1:0] m_awvalid;
    logic     [NUM_MASTERS-1:0] m_awready;
    axi4_aw_t [NUM_MASTERS-1:0] m_aw;
    logic     [NUM_MASTERS-1:0] m_wvalid;
    logic     [NUM_MASTERS-1:0] m_wready;
    axi4_w_t  [NUM_MASTERS-1:0] m_w;
    logic     [NUM_MASTERS-1:0] m_bvalid;
    logic     [NUM_MASTERS-1:0] m_bready;
    axi4_b_t  [NUM_MASTERS-1:0] m_b;
    logic     [NUM_MASTERS-1:0] m_arvalid;
    logic     [NUM_MASTERS-1:0] m_arready;
    axi4_ar_t [NUM_MASTERS-1:0] m_ar;
    logic     [NUM_MASTERS-1:0] m_rvalid;
    logic     [NUM_MASTERS-1:0] m_rready;
    axi4_r_t  [NUM_MASTERS-1:0] m_r;

    logic     [NUM_SLAVES-1:0]  s_awvalid;
    logic     [NUM_SLAVES-1:0]  s_awready;
    axi4_aw_t [NUM_SLAVES-1:0]  s_aw;
    logic     [NUM_SLAVES-1:0]  s_wvalid;
    logic     [NUM_SLAVES-1:0]  s_wready;
    axi4_w_t  [NUM_SLAVES-1:0]  s_w;
    logic     [NUM_SLAVES-1:0]  s_bvalid;
    logic     [NUM_SLAVES-1:0]  s_bready;
    axi4_b_t  [NUM_SLAVES-1:0]  s_b;
    logic     [NUM_SLAVES-1:0]  s_arvalid;
    logic     [NUM_SLAVES-1:0]  s_arready;
    axi4_ar_t [NUM_SLAVES-1:0]  s_ar;
    logic     [NUM_SLAVES-1:0]  s_rvalid;
    logic     [NUM_SLAVES-1:0]  s_rready;
    axi4_r_t  [NUM_SLAVES-1:0]  s_r;

    // Slave 1 -> axi4_to_lite -> simple MMIO register file
    logic [31:0] mmio_addr;
    logic        mmio_re, mmio_we;
    logic [31:0] mmio_wdata, mmio_rdata;
    logic [3:0]  mmio_wstrb;
    logic [31:0] mmio_regs [0:15];

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            for (int i = 0; i < 16; i++) mmio_regs[i] <= 32'b0;
            mmio_rdata <= 32'b0;
        end else begin
            if (mmio_we) mmio_regs[mmio_addr[5:2]] <= mmio_wdata;
            if (mmio_re) mmio_rdata <= mmio_regs[mmio_addr[5:2]];
        end
    end

    axi4_xbar #(
        .NUM_MASTERS(NUM_MASTERS),
        .NUM_SLAVES (NUM_SLAVES)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .m_awvalid(m_awvalid), .m_awready(m_awready), .m_aw(m_aw),
        .m_wvalid(m_wvalid),   .m_wready(m_wready),   .m_w(m_w),
        .m_bvalid(m_bvalid),   .m_bready(m_bready),   .m_b(m_b),
        .m_arvalid(m_arvalid), .m_arready(m_arready), .m_ar(m_ar),
        .m_rvalid(m_rvalid),   .m_rready(m_rready),   .m_r(m_r),
        .s_awvalid(s_awvalid), .s_awready(s_awready), .s_aw(s_aw),
        .s_wvalid(s_wvalid),   .s_wready(s_wready),   .s_w(s_w),
        .s_bvalid(s_bvalid),   .s_bready(s_bready),   .s_b(s_b),
        .s_arvalid(s_arvalid), .s_arready(s_arready), .s_ar(s_ar),
        .s_rvalid(s_rvalid),   .s_rready(s_rready),   .s_r(s_r)
    );

    axi4_to_lite u_bridge (
        .clk(clk), .rst_n(rst_n),
        .s_awvalid(s_awvalid[1]), .s_awready(s_awready[1]), .s_aw(s_aw[1]),
        .s_wvalid(s_wvalid[1]),   .s_wready(s_wready[1]),   .s_w(s_w[1]),
        .s_bvalid(s_bvalid[1]),   .s_bready(s_bready[1]),   .s_b(s_b[1]),
        .s_arvalid(s_arvalid[1]), .s_arready(s_arready[1]), .s_ar(s_ar[1]),
        .s_rvalid(s_rvalid[1]),   .s_rready(s_rready[1]),   .s_r(s_r[1]),
        .bus_addr(mmio_addr), .bus_read_en(mmio_re), .bus_write_en(mmio_we),
        .bus_wdata(mmio_wdata), .bus_wstrb(mmio_wstrb), .bus_rdata(mmio_rdata)
    );

    // Simple Slave 0 (Main RAM behavioral AXI4 slave with backpressure)
    logic [31:0] s0_mem [0:255];
    logic        s0_wr_busy, s0_bvalid_q;
    logic [3:0]  s0_awid_q, s0_arid_q;
    logic [31:0] s0_waddr_q, s0_raddr_q;
    logic [7:0]  s0_rlen_q;
    logic        s0_rd_busy;
    logic        inject_s0_stall;

    assign s_awready[0] = !s0_wr_busy && !s0_bvalid_q && !inject_s0_stall;
    assign s_wready[0]  = s0_wr_busy && !inject_s0_stall;
    assign s_bvalid[0]  = s0_bvalid_q;
    assign s_b[0].id    = s0_awid_q;
    assign s_b[0].resp  = AXI_RESP_OKAY;

    assign s_arready[0] = !s0_rd_busy && !inject_s0_stall;
    assign s_rvalid[0]  = s0_rd_busy && !inject_s0_stall;
    assign s_r[0].id    = s0_arid_q;
    assign s_r[0].data  = s0_mem[s0_raddr_q[9:2]];
    assign s_r[0].resp  = AXI_RESP_OKAY;
    assign s_r[0].last  = (s0_rlen_q == 8'd0);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            s0_wr_busy <= 1'b0;
            s0_bvalid_q <= 1'b0;
            s0_rd_busy <= 1'b0;
            for (int i = 0; i < 256; i++) s0_mem[i] <= 32'b0;
        end else begin
            if (s_awvalid[0] && s_awready[0]) begin
                s0_wr_busy <= 1'b1;
                s0_awid_q  <= s_aw[0].id;
                s0_waddr_q <= s_aw[0].addr;
            end
            if (s_wvalid[0] && s_wready[0]) begin
                s0_mem[s0_waddr_q[9:2]] <= s_w[0].data;
                s0_waddr_q <= s0_waddr_q + 32'd4;
                if (s_w[0].last) begin
                    s0_wr_busy  <= 1'b0;
                    s0_bvalid_q <= 1'b1;
                end
            end
            if (s_bvalid[0] && s_bready[0]) s0_bvalid_q <= 1'b0;

            if (s_arvalid[0] && s_arready[0]) begin
                s0_rd_busy <= 1'b1;
                s0_arid_q  <= s_ar[0].id;
                s0_raddr_q <= s_ar[0].addr;
                s0_rlen_q  <= s_ar[0].len;
            end else if (s_rvalid[0] && s_rready[0]) begin
                if (s0_rlen_q == 8'd0) begin
                    s0_rd_busy <= 1'b0;
                end else begin
                    s0_rlen_q  <= s0_rlen_q - 8'd1;
                    s0_raddr_q <= s0_raddr_q + 32'd4;
                end
            end
        end
    end

    always #5 clk = ~clk;

    int pass_count = 0;
    int fail_count = 0;

    initial begin
        clk = 0; rst_n = 0; inject_s0_stall = 0;
        m_awvalid = '0; m_wvalid = '0; m_bready = '1;
        m_arvalid = '0; m_rready = '1;
        for (int m = 0; m < NUM_MASTERS; m++) begin
            m_aw[m] = '0; m_w[m] = '0; m_ar[m] = '0;
        end
        #25; rst_n = 1;

        // Test 1: Concurrent M0 + M1 + M2 + M3 4-beat write bursts to S0
        @(negedge clk);
        m_awvalid[0] = 1; m_aw[0] = '{id:4'd1, addr:32'h8000_0000, len:8'd3, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        m_awvalid[1] = 1; m_aw[1] = '{id:4'd2, addr:32'h8000_0100, len:8'd3, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        m_awvalid[2] = 1; m_aw[2] = '{id:4'd3, addr:32'h8000_0200, len:8'd3, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        m_awvalid[3] = 1; m_aw[3] = '{id:4'd4, addr:32'h8000_0300, len:8'd3, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};

        begin
            automatic int b_cnt [4] = '{0, 0, 0, 0};
            automatic int m_beat [4] = '{0, 0, 0, 0};
            for (int cyc = 0; cyc < 80 && (b_cnt[0] == 0 || b_cnt[1] == 0 || b_cnt[2] == 0 || b_cnt[3] == 0); cyc++) begin
                @(negedge clk);
                for (int m = 0; m < 4; m++) begin
                    m_wvalid[m] = (m_beat[m] < 4);
                    m_w[m] = '{data:(32'hA000_0000 + (m << 24) + m_beat[m]), strb:4'hF, last:(m_beat[m] == 3)};
                end
                @(posedge clk);
                for (int m = 0; m < 4; m++) begin
                    if (m_awvalid[m] && m_awready[m]) m_awvalid[m] = 0;
                    if (m_wvalid[m]  && m_wready[m])  m_beat[m]++;
                    if (m_bvalid[m]  && m_bready[m])  b_cnt[m]++;
                end
            end
            m_wvalid = '0;
            if (b_cnt[0] == 1 && b_cnt[1] == 1 && b_cnt[2] == 1 && b_cnt[3] == 1 &&
                s0_mem[0] == 32'hA000_0000 && s0_mem[64] == 32'hA100_0000 &&
                s0_mem[128] == 32'hA200_0000 && s0_mem[192] == 32'hA300_0000) begin
                $display("[PASS] Test 1: Concurrent 4-master (M0+M1+M2+M3) bursts to S0 succeeded");
                pass_count++;
            end else begin
                $error("[FAIL] Test 1: b={%0d,%0d,%0d,%0d} mem={%08h,%08h,%08h,%08h}",
                       b_cnt[0], b_cnt[1], b_cnt[2], b_cnt[3],
                       s0_mem[0], s0_mem[64], s0_mem[128], s0_mem[192]);
                fail_count++;
            end
        end

        // Test 2: M0 read burst from S0 with backpressure (inject_s0_stall)
        @(negedge clk);
        m_arvalid[0] = 1;
        m_ar[0] = '{id:4'd3, addr:32'h8000_0100, len:8'd3, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        begin
            int rbeat = 0;
            logic [31:0] rbuf [0:3];
            for (int cyc = 0; cyc < 30 && rbeat < 4; cyc++) begin
                @(negedge clk);
                inject_s0_stall = (cyc % 3 == 1);
                @(posedge clk);
                if (m_arvalid[0] && m_arready[0]) m_arvalid[0] = 0;
                if (m_rvalid[0] && m_rready[0]) begin
                    rbuf[rbeat] = m_r[0].data;
                    rbeat++;
                end
            end
            inject_s0_stall = 0;
            if (rbeat == 4 && rbuf[0] == 32'hA100_0000 && rbuf[3] == 32'hA100_0003) begin
                $display("[PASS] Test 2: M0 read burst with slave backpressure matched");
                pass_count++;
            end else begin
                $error("[FAIL] Test 2: rbeat=%0d rbuf0=%08h rbuf3=%08h", rbeat, rbuf[0], rbuf[3]);
                fail_count++;
            end
        end

        // Test 3: M0 MMIO write + read via S1 (axi4_to_lite) at 0x1000_0008
        @(negedge clk);
        m_awvalid[0] = 1; m_aw[0] = '{id:4'd4, addr:32'h1000_0008, len:8'd0, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        m_wvalid[0]  = 1; m_w[0]  = '{data:32'hCAFE_1234, strb:4'hF, last:1'b1};
        for (int cyc = 0; cyc < 15; cyc++) begin
            @(posedge clk);
            if (m_awvalid[0] && m_awready[0]) m_awvalid[0] = 0;
            if (m_wvalid[0]  && m_wready[0])  m_wvalid[0]  = 0;
            if (m_bvalid[0]  && m_bready[0])  break;
        end
        @(negedge clk);
        m_arvalid[0] = 1; m_ar[0] = '{id:4'd5, addr:32'h1000_0008, len:8'd0, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        begin
            logic [31:0] got = 0;
            for (int cyc = 0; cyc < 15; cyc++) begin
                @(posedge clk);
                if (m_arvalid[0] && m_arready[0]) m_arvalid[0] = 0;
                if (m_rvalid[0]  && m_rready[0]) begin got = m_r[0].data; break; end
            end
            if (got == 32'hCAFE_1234) begin
                $display("[PASS] Test 3: S1 MMIO bridge write/readback matched 0xCAFE1234");
                pass_count++;
            end else begin
                $error("[FAIL] Test 3: MMIO expected 0xCAFE1234, got %08h", got);
                fail_count++;
            end
        end

        $display("=== AXI4 Crossbar Summary: %0d Passed, %0d Failed ===", pass_count, fail_count);
        if (fail_count > 0) $fatal(1, "TESTBENCH FAILED: %0d error(s)", fail_count);
        $finish;
    end
endmodule
