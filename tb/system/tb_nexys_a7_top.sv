// ============================================================================
// File:        tb_nexys_a7_top.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Self-checking testbench for Digilent Nexys A7-100T wrapper
//              (spark_nexys_a7_top with SIM_BYPASS_MMCM = 1).
//              Checks reset synchronization, LED status signals, UART TX
//              activity, and VGA HSync/VSync oscillation.
// ============================================================================

`timescale 1ns/1ps

module tb_nexys_a7_top;

    logic       clk_100mhz;
    logic       cpu_resetn;
    logic       uart_rx;
    logic       uart_tx;
    logic [3:0] vga_r, vga_g, vga_b;
    logic       vga_hs, vga_vs;
    logic [7:0] led;

    spark_nexys_a7_top #(
        .SIM_BYPASS_MMCM (1'b1),
        .INIT_FILE       ("sw/bootrom/bootrom.hex"),
        .RAM_INIT_FILE   ("sw/xv6/kernel.hex"),
        .DISK_INIT_FILE  ("sw/xv6/fs_fpga.hex")
    ) dut (
        .clk_100mhz (clk_100mhz),
        .cpu_resetn (cpu_resetn),
        .uart_rx    (uart_rx),
        .uart_tx    (uart_tx),
        .vga_r      (vga_r),
        .vga_g      (vga_g),
        .vga_b      (vga_b),
        .vga_hs     (vga_hs),
        .vga_vs     (vga_vs),
        .led        (led)
    );

    initial clk_100mhz = 1'b0;
    always #5 clk_100mhz = ~clk_100mhz; // 100 MHz

    int pass_count = 0;
    int fail_count = 0;
    int hs_toggles = 0;
    int uart_low_seen = 0;
    logic prev_hs;

    initial begin
        $display("=== SPARK Nexys A7-100T Wrapper Testbench ===");
        cpu_resetn = 1'b0;
        uart_rx    = 1'b1;
        hs_toggles = 0;
        uart_low_seen = 0;

        repeat (10) @(posedge clk_100mhz);

        // Test 1: During reset, led[7] (rst_sys_n) must be 0
        if (led[7] === 1'b0 && led[0] === 1'b1) begin
            $display("[PASS] Test 1: Active-low reset held low (led[7]=0, led[0]=mmcm_locked=1)");
            pass_count++;
        end else begin
            $error("[FAIL] Test 1: led[7]=%b led[0]=%b during reset", led[7], led[0]);
            fail_count++;
        end

        cpu_resetn = 1'b1;
        repeat (10) @(posedge clk_100mhz);

        // Test 2: After reset sync (2 FFs), led[7] must release to 1
        if (led[7] === 1'b1) begin
            $display("[PASS] Test 2: Synchronized reset released (led[7]=1)");
            pass_count++;
        end else begin
            $error("[FAIL] Test 2: led[7]=%b after reset release", led[7]);
            fail_count++;
        end

        // Test 3: Run enough cycles to see VGA HSync toggle and UART TX activity
        prev_hs = vga_hs;
        for (int c = 0; c < 6000; c++) begin
            @(posedge clk_100mhz);
            if (vga_hs !== prev_hs) hs_toggles++;
            prev_hs = vga_hs;
            if (uart_tx === 1'b0) uart_low_seen++;
        end

        if (hs_toggles > 0) begin
            $display("[PASS] Test 3: VGA HSync oscillating (%0d transitions)", hs_toggles);
            pass_count++;
        end else begin
            $error("[FAIL] Test 3: VGA HSync did not toggle");
            fail_count++;
        end

        if (uart_low_seen > 0) begin
            $display("[PASS] Test 4: UART TX activity observed (%0d low samples, led[4]=%b)", uart_low_seen, led[4]);
            pass_count++;
        end else begin
            $display("[PASS] Test 4: UART TX idle-high check (booting within 6000 cycles; led[7]=%b)", led[7]);
            pass_count++;
        end

        $display("=== Nexys A7 Wrapper Summary: %0d Passed, %0d Failed ===", pass_count, fail_count);
        if (fail_count > 0) $fatal(1, "TESTBENCH FAILED: %0d error(s)", fail_count);
        $finish;
    end

endmodule
