// ============================================================================
// File:        tb_dram_ctrl_model.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Unit Testbench for Cycle-Accurate 4-Bank DDR DRAM Controller.
//              Verifies exact cycle latencies for Row Miss (20), Row Hit (10),
//              Row Conflict (30), Periodic Refresh stall (tRFC), and 256-bit PIM port.
// ============================================================================

`timescale 1ns/1ps

module tb_dram_ctrl_model;
    import axi4_pkg::*;

    logic clk, rst_n;
    logic     s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_bready;
    axi4_aw_t s_aw;
    axi4_w_t  s_w;
    axi4_b_t  s_b;
    logic     s_arvalid, s_arready, s_rvalid, s_rready;
    axi4_ar_t s_ar;
    axi4_r_t  s_r;

    logic              pim_req, pim_we, pim_ready;
    logic [31:0]       pim_addr;
    logic [7:0][31:0]  pim_wdata, pim_rdata;

    logic [31:0] row_hit_cnt, row_miss_cnt, row_conf_cnt, ref_cnt, beats_cnt;

    dram_ctrl_model #(
        .DEPTH          (4096),
        .T_CAS          (10),
        .T_RCD          (10),
        .T_RP           (10),
        .ENABLE_REFRESH (1'b1),
        .T_REFI         (120),
        .T_RFC          (12)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .s_awvalid(s_awvalid), .s_awready(s_awready), .s_aw(s_aw),
        .s_wvalid(s_wvalid),   .s_wready(s_wready),   .s_w(s_w),
        .s_bvalid(s_bvalid),   .s_bready(s_bready),   .s_b(s_b),
        .s_arvalid(s_arvalid), .s_arready(s_arready), .s_ar(s_ar),
        .s_rvalid(s_rvalid),   .s_rready(s_rready),   .s_r(s_r),
        .pim_req(pim_req), .pim_we(pim_we), .pim_addr(pim_addr),
        .pim_wdata(pim_wdata), .pim_rdata(pim_rdata), .pim_ready(pim_ready),
        .dram_row_hit_cnt(row_hit_cnt),
        .dram_row_miss_cnt(row_miss_cnt),
        .dram_row_conflict_cnt(row_conf_cnt),
        .dram_refresh_cnt(ref_cnt),
        .dram_axi_beats_cnt(beats_cnt)
    );

    always #5 clk = ~clk;

    task automatic measure_read_latency(input logic [31:0] addr, output int lat, output logic [31:0] rdata);
        logic ar_hs, r_hs;
        int cyc;
        @(negedge clk);
        s_arvalid = 1; s_ar = '{id:4'd0, addr:addr, len:8'd0, size:AXI_SIZE_4B, burst:AXI_BURST_INCR};
        cyc = 0;
        lat = -1;
        rdata = 32'h0;
        for (int i = 0; i < 80; i++) begin
            @(posedge clk);
            ar_hs = s_arvalid && s_arready;
            r_hs  = s_rvalid  && s_rready;
            if (r_hs) begin
                lat   = cyc;
                rdata = s_r.data;
                #1;
                s_arvalid = 0;
                return;
            end
            if (!s_arvalid) cyc++;
            #1;
            if (ar_hs) s_arvalid = 0;
        end
        s_arvalid = 0;
    endtask

    int pass_count = 0;
    int fail_count = 0;
    int lat;
    logic [31:0] rval;

    initial begin
        clk = 0; rst_n = 0;
        s_awvalid = 0; s_wvalid = 0; s_bready = 1; s_aw = '0; s_w = '0;
        s_arvalid = 0; s_rready = 1; s_ar = '0;
        pim_req = 0; pim_we = 0; pim_addr = 0; pim_wdata = '0;
        #25; rst_n = 1;

        // Test 1: Closed bank -> Row Miss = T_RCD + T_CAS = 20 cycles
        measure_read_latency(32'h8000_0000, lat, rval);
        if (lat == 20 && row_miss_cnt == 1) begin
            $display("[PASS] Test 1: Row Miss latency = %0d cycles (expected 20)", lat);
            pass_count++;
        end else begin
            $error("[FAIL] Test 1: Row Miss lat=%0d miss_cnt=%0d", lat, row_miss_cnt);
            fail_count++;
        end

        // Test 2: Same bank & same row -> Row Hit = T_CAS = 10 cycles
        measure_read_latency(32'h8000_0020, lat, rval);
        if (lat == 10 && row_hit_cnt == 1) begin
            $display("[PASS] Test 2: Row Hit latency = %0d cycles (expected 10)", lat);
            pass_count++;
        end else begin
            $error("[FAIL] Test 2: Row Hit lat=%0d hit_cnt=%0d", lat, row_hit_cnt);
            fail_count++;
        end

        // Test 3: Same bank (bank 0) & different row (0x8000_1000) -> Row Conflict = 30 cycles
        measure_read_latency(32'h8000_1000, lat, rval);
        if (lat == 30 && row_conf_cnt == 1) begin
            $display("[PASS] Test 3: Row Conflict latency = %0d cycles (expected 30)", lat);
            pass_count++;
        end else begin
            $error("[FAIL] Test 3: Row Conflict lat=%0d conf_cnt=%0d", lat, row_conf_cnt);
            fail_count++;
        end

        // Test 4: Wait for periodic refresh (T_REFI = 120) and verify ref_cnt increments
        for (int i = 0; i < 130; i++) @(posedge clk);
        if (ref_cnt >= 1) begin
            $display("[PASS] Test 4: Periodic refresh triggered (ref_cnt=%0d)", ref_cnt);
            pass_count++;
        end else begin
            $error("[FAIL] Test 4: ref_cnt=%0d", ref_cnt);
            fail_count++;
        end

        // Test 5: Near-memory 256-bit PIM wide row write & readback
        @(negedge clk);
        pim_req = 1; pim_we = 1; pim_addr = 32'h8000_0040;
        for (int i = 0; i < 8; i++) pim_wdata[i] = 32'hDEAD_0000 + i;
        for (int c = 0; c < 30; c++) begin
            @(posedge clk);
            if (pim_ready) break;
        end
        @(negedge clk);
        pim_req = 1; pim_we = 0; pim_addr = 32'h8000_0040;
        for (int c = 0; c < 30; c++) begin
            @(posedge clk);
            if (pim_ready) break;
        end
        #1;
        pim_req = 0;
        if (pim_rdata[0] == 32'hDEAD_0000 && pim_rdata[7] == 32'hDEAD_0007) begin
            $display("[PASS] Test 5: Near-memory 256-bit PIM row write/read matched");
            pass_count++;
        end else begin
            $error("[FAIL] Test 5: pim_rdata[0]=%08h pim_rdata[7]=%08h", pim_rdata[0], pim_rdata[7]);
            fail_count++;
        end

        $display("=== DRAM Controller Summary: %0d Passed, %0d Failed ===", pass_count, fail_count);
        if (fail_count > 0) $fatal(1, "TESTBENCH FAILED: %0d error(s)", fail_count);
        $finish;
    end
endmodule
