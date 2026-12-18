// ============================================================================
// File:        tb_gpu_2d.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Unit Testbench for 2D Command-Queue GPU Blitter.
//              Verifies FILL_RECT, DRAW_LINE, BLIT_RECT, SWAP_BUFFERS,
//              pixel-exact DRAM framebuffer output, and gpu_done_irq.
// ============================================================================

`timescale 1ns/1ps

module tb_gpu_2d;
    import axi4_pkg::*;

    logic clk, rst_n;
    logic        cs, re, we;
    logic [15:0] addr;
    logic [31:0] wdata, rdata;

    logic     m_awvalid, m_awready, m_wvalid, m_wready, m_bvalid, m_bready;
    axi4_aw_t m_aw;
    axi4_w_t  m_w;
    axi4_b_t  m_b;
    logic     m_arvalid, m_arready, m_rvalid, m_rready;
    axi4_ar_t m_ar;
    axi4_r_t  m_r;

    logic        doorbell_pulse, gpu_done_irq, gpu_active;
    logic [31:0] fb_front_base_out, gpu_cmd_cnt;

    gpu_2d_top dut (
        .clk(clk), .rst_n(rst_n),
        .cs(cs), .read_en(re), .write_en(we),
        .addr(addr), .write_data(wdata), .read_data(rdata),
        .m_awvalid(m_awvalid), .m_awready(m_awready), .m_aw(m_aw),
        .m_wvalid(m_wvalid),   .m_wready(m_wready),   .m_w(m_w),
        .m_bvalid(m_bvalid),   .m_bready(m_bready),   .m_b(m_b),
        .m_arvalid(m_arvalid), .m_arready(m_arready), .m_ar(m_ar),
        .m_rvalid(m_rvalid),   .m_rready(m_rready),   .m_r(m_r),
        .vsync_in(1'b0), .doorbell_pulse(doorbell_pulse), .coh_ready(1'b1),
        .gpu_done_irq(gpu_done_irq), .fb_front_base_out(fb_front_base_out),
        .gpu_active(gpu_active), .gpu_cmd_cnt(gpu_cmd_cnt)
    );

    // Behavioral AXI4 DRAM (4096 words = 16 KB, stride=32 pixels for compact TB)
    logic [31:0] dram [0:4095];
    logic        wr_busy, bvalid_q, rd_busy;
    logic [31:0] waddr_q, raddr_q;
    logic [7:0]  rlen_q;

    assign m_awready = !wr_busy && !bvalid_q;
    assign m_wready  = wr_busy;
    assign m_bvalid  = bvalid_q;
    assign m_b.id    = 4'd3;
    assign m_b.resp  = AXI_RESP_OKAY;

    assign m_arready = !rd_busy;
    assign m_rvalid  = rd_busy;
    assign m_r.id    = 4'd3;
    assign m_r.data  = dram[raddr_q[13:2]];
    assign m_r.resp  = AXI_RESP_OKAY;
    assign m_r.last  = (rlen_q == 8'd0);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            wr_busy <= 0; bvalid_q <= 0; rd_busy <= 0;
            for (int i = 0; i < 4096; i++) dram[i] <= 32'b0;
        end else begin
            if (m_awvalid && m_awready) begin wr_busy <= 1; waddr_q <= m_aw.addr; end
            if (m_wvalid && m_wready) begin
                logic [31:0] cur;
                cur = dram[waddr_q[13:2]];
                if (m_w.strb[0]) cur[ 7: 0] = m_w.data[ 7: 0];
                if (m_w.strb[1]) cur[15: 8] = m_w.data[15: 8];
                if (m_w.strb[2]) cur[23:16] = m_w.data[23:16];
                if (m_w.strb[3]) cur[31:24] = m_w.data[31:24];
                dram[waddr_q[13:2]] <= cur;
                waddr_q <= waddr_q + 4;
                if (m_w.last) begin wr_busy <= 0; bvalid_q <= 1; end
            end
            if (m_bvalid && m_bready) bvalid_q <= 0;

            if (m_arvalid && m_arready) begin rd_busy <= 1; raddr_q <= m_ar.addr; rlen_q <= m_ar.len; end
            else if (m_rvalid && m_rready) begin
                if (rlen_q == 0) rd_busy <= 0;
                else begin rlen_q <= rlen_q - 1; raddr_q <= raddr_q + 4; end
            end
        end
    end

    always #5 clk = ~clk;

    task automatic mmio_write(input logic [15:0] a, input logic [31:0] d);
        @(negedge clk); cs = 1; we = 1; re = 0; addr = a; wdata = d;
        @(negedge clk); cs = 0; we = 0;
    endtask

    function automatic logic [15:0] read_px(input logic [31:0] base, input int x, input int y);
        int idx = y * 32 + x;
        logic [31:0] w = dram[(base[13:2]) + (idx >> 1)];
        return (idx & 1) ? w[31:16] : w[15:0];
    endfunction

    int pass_count = 0, fail_count = 0;

    initial begin
        clk = 0; rst_n = 0; cs = 0; re = 0; we = 0; addr = 0; wdata = 0;
        #25; rst_n = 1;

        // FB_FRONT = 0x8000_1000, FB_BACK = 0x8000_2000, STRIDE = 32
        // CMD_RING = 0x8000_0000, SIZE = 16
        // SPRITE   = 0x8000_0400 (4x2 = 8 px = 4 words)
        dram[256 + 0] = 32'h0AAA_0111;
        dram[256 + 1] = 32'h0CCC_0BBB;
        dram[256 + 2] = 32'h0222_0DDD;
        dram[256 + 3] = 32'h0444_0333;

        mmio_write(16'h00, 32'h8000_0000);
        mmio_write(16'h04, 32'd16);
        mmio_write(16'h10, 32'h8000_1000);
        mmio_write(16'h14, 32'h8000_2000);
        mmio_write(16'h18, 32'd32);

        // Cmd 0: FILL_RECT (x=2, y=1, w=6, h=4, color=0x0F00)
        dram[0] = 32'h01;
        dram[1] = {16'd1, 16'd2};
        dram[2] = {16'd4, 16'd6};
        dram[3] = 32'h0F00;

        // Cmd 1: DRAW_LINE (0,0) -> (3,3), color=0x00F0
        dram[4] = 32'h02;
        dram[5] = {16'd0, 16'd0};
        dram[6] = {16'd3, 16'd3};
        dram[7] = 32'h00F0;

        // Cmd 2: BLIT_RECT (src=0x8000_0400, dst=(10, 2), w=4, h=2)
        dram[8]  = 32'h03;
        dram[9]  = 32'h8000_0400;
        dram[10] = {16'd2, 16'd10};
        dram[11] = {16'd2, 16'd4};

        // Cmd 3: SWAP_BUFFERS
        dram[12] = 32'h04;
        dram[13] = 32'h0;
        dram[14] = 32'h0;
        dram[15] = 32'h0;

        mmio_write(16'h08, 32'd4); // Ring doorbell for 4 commands
        for (int c = 0; c < 1000; c++) begin
            @(posedge clk);
            if (gpu_done_irq) break;
        end

        // After SWAP, old FB_BACK (0x8000_2000) is now fb_front_base_out!
        if (fb_front_base_out == 32'h8000_2000 && gpu_done_irq && gpu_cmd_cnt == 4) begin
            $display("[PASS] Test 1: SWAP_BUFFERS updated front=0x80002000 & raised IRQ (cmds=4)");
            pass_count++;
        end else begin
            $error("[FAIL] Test 1: front=%08h irq=%0d cmds=%0d", fb_front_base_out, gpu_done_irq, gpu_cmd_cnt);
            fail_count++;
        end

        if (read_px(32'h8000_2000, 2, 1) == 16'h0F00 && read_px(32'h8000_2000, 7, 4) == 16'h0F00 && read_px(32'h8000_2000, 8, 4) == 16'h0000) begin
            $display("[PASS] Test 2: FILL_RECT pixels exact");
            pass_count++;
        end else begin
            $error("[FAIL] Test 2: FILL_RECT mismatch (%04h, %04h, %04h)",
                   read_px(32'h8000_2000, 2, 1), read_px(32'h8000_2000, 7, 4), read_px(32'h8000_2000, 8, 4));
            fail_count++;
        end

        if (read_px(32'h8000_2000, 0, 0) == 16'h00F0 && read_px(32'h8000_2000, 1, 1) == 16'h00F0 &&
            read_px(32'h8000_2000, 2, 2) == 16'h00F0 && read_px(32'h8000_2000, 3, 3) == 16'h00F0) begin
            $display("[PASS] Test 3: DRAW_LINE Bresenham diagonal exact");
            pass_count++;
        end else begin
            $error("[FAIL] Test 3: DRAW_LINE mismatch (%04h,%04h,%04h,%04h)",
                   read_px(32'h8000_2000,0,0), read_px(32'h8000_2000,1,1), read_px(32'h8000_2000,2,2), read_px(32'h8000_2000,3,3));
            fail_count++;
        end

        if (read_px(32'h8000_2000, 10, 2) == 16'h0111 && read_px(32'h8000_2000, 13, 3) == 16'h0444) begin
            $display("[PASS] Test 4: BLIT_RECT sprite copy exact");
            pass_count++;
        end else begin
            $error("[FAIL] Test 4: BLIT_RECT mismatch (%04h, %04h)",
                   read_px(32'h8000_2000, 10, 2), read_px(32'h8000_2000, 13, 3));
            fail_count++;
        end

        $display("=== GPU 2D Blitter Summary: %0d Passed, %0d Failed ===", pass_count, fail_count);
        if (fail_count > 0) $fatal(1, "TESTBENCH FAILED: %0d error(s)", fail_count);
        $finish;
    end
endmodule
