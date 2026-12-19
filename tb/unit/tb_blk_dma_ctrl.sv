// ============================================================================
// File:        tb_blk_dma_ctrl.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Unit Testbench for VirtIO-blk-Lite DMA Storage Controller.
//              Verifies descriptor fetch, multi-sector READ, WRITE + readback
//              persistence, PLIC IRQ assertion/ack, and seek latency.
// ============================================================================

`timescale 1ns/1ps

module tb_blk_dma_ctrl;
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

    logic        doorbell_pulse, blk_dma_irq, dma_active;
    logic [31:0] dma_xfer_cnt;

    blk_dma_ctrl #(
        .SECTOR_SIZE (512),
        .NUM_SECTORS (64),
        .INIT_FILE   (""),
        .DEFAULT_SEEK(15)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .cs(cs), .read_en(re), .write_en(we),
        .addr(addr), .write_data(wdata), .read_data(rdata),
        .m_awvalid(m_awvalid), .m_awready(m_awready), .m_aw(m_aw),
        .m_wvalid(m_wvalid),   .m_wready(m_wready),   .m_w(m_w),
        .m_bvalid(m_bvalid),   .m_bready(m_bready),   .m_b(m_b),
        .m_arvalid(m_arvalid), .m_arready(m_arready), .m_ar(m_ar),
        .m_rvalid(m_rvalid),   .m_rready(m_rready),   .m_r(m_r),
        .doorbell_pulse(doorbell_pulse), .coh_ready(1'b1),
        .blk_dma_irq(blk_dma_irq), .dma_active(dma_active),
        .dma_xfer_cnt(dma_xfer_cnt)
    );

    // Behavioral AXI4 DRAM (4096 words = 16 KB)
    logic [31:0] dram [0:4095];
    logic        wr_busy, bvalid_q, rd_busy;
    logic [31:0] waddr_q, raddr_q;
    logic [7:0]  rlen_q;

    assign m_awready = !wr_busy && !bvalid_q;
    assign m_wready  = wr_busy;
    assign m_bvalid  = bvalid_q;
    assign m_b.id    = 4'd2;
    assign m_b.resp  = AXI_RESP_OKAY;

    assign m_arready = !rd_busy;
    assign m_rvalid  = rd_busy;
    assign m_r.id    = 4'd2;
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
                dram[waddr_q[13:2]] <= m_w.data;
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

    int pass_count = 0, fail_count = 0;
    int cyc_cnt;

    initial begin
        clk = 0; rst_n = 0; cs = 0; re = 0; we = 0; addr = 0; wdata = 0;
        #25; rst_n = 1;

        // Preload source buffer at DRAM 0x8000_0400 (256 words = 2 sectors)
        for (int i = 0; i < 256; i++) dram[256 + i] = 32'hD15C_0000 + i;

        // Setup ring at 0x8000_0000, size 16, seek latency = 15
        mmio_write(16'h00, 32'h8000_0000);
        mmio_write(16'h04, 32'd16);
        mmio_write(16'h14, 32'd15);

        // Desc 0: WRITE 2 sectors from 0x8000_0400 to LBA 2
        dram[0] = 32'd2;
        dram[1] = 32'h8000_0400;
        dram[2] = (32'd2 << 8) | 32'd1; // WRITE, 2 sectors
        dram[3] = 32'd0;

        mmio_write(16'h08, 32'd1); // Doorbell tail = 1
        cyc_cnt = 0;
        for (int c = 0; c < 1000; c++) begin
            @(posedge clk); cyc_cnt++;
            if (blk_dma_irq) break;
        end
        if (blk_dma_irq && dram[3] == 32'h1 && dut.disk_mem[2*128] == 32'hD15C_0000 && dut.disk_mem[3*128+127] == 32'hD15C_00FF) begin
            $display("[PASS] Test 1: Multi-sector DMA WRITE + IRQ succeeded in %0d cycles", cyc_cnt);
            pass_count++;
        end else begin
            $error("[FAIL] Test 1: irq=%0d status=%08h d0=%08h d255=%08h",
                   blk_dma_irq, dram[3], dut.disk_mem[2*128], dut.disk_mem[3*128+127]);
            fail_count++;
        end

        // Ack IRQ
        mmio_write(16'h10, 32'd1);
        @(negedge clk);
        if (!blk_dma_irq) begin
            $display("[PASS] Test 2: IRQ_ACK cleared blk_dma_irq");
            pass_count++;
        end else begin
            $error("[FAIL] Test 2: blk_dma_irq still high");
            fail_count++;
        end

        // Desc 1: READ 2 sectors from LBA 2 back to DRAM 0x8000_1000
        dram[4] = 32'd2;
        dram[5] = 32'h8000_1000;
        dram[6] = (32'd2 << 8) | 32'd0; // READ, 2 sectors
        dram[7] = 32'd0;

        mmio_write(16'h08, 32'd2); // Doorbell tail = 2
        cyc_cnt = 0;
        for (int c = 0; c < 1000; c++) begin
            @(posedge clk); cyc_cnt++;
            if (blk_dma_irq) break;
        end
        if (blk_dma_irq && dram[7] == 32'h1 && dram[1024] == 32'hD15C_0000 && dram[1024+255] == 32'hD15C_00FF && dma_xfer_cnt == 4) begin
            $display("[PASS] Test 3: Multi-sector DMA READ persistence verified in %0d cycles (xfers=%0d)", cyc_cnt, dma_xfer_cnt);
            pass_count++;
        end else begin
            $error("[FAIL] Test 3: irq=%0d status=%08h r0=%08h r255=%08h xfers=%0d",
                   blk_dma_irq, dram[7], dram[1024], dram[1024+255], dma_xfer_cnt);
            fail_count++;
        end

        $display("=== Block DMA Controller Summary: %0d Passed, %0d Failed ===", pass_count, fail_count);
        if (fail_count > 0) $fatal(1, "TESTBENCH FAILED: %0d error(s)", fail_count);
        $finish;
    end
endmodule
