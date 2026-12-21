// ============================================================================
// File:        spark_nexys_a7_top.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Digilent Nexys A7-100T (xc7a100tcsg324-1) Board-Level Wrapper.
//
//              Clocking: MMCME2_BASE (100 MHz -> 1000 MHz VCO)
//                        CLKOUT0 = 50.00 MHz (clk_sys)
//                        CLKOUT1 = 25.00 MHz (clk_vga, 0.70% from 25.175 MHz)
//              Memory:   256 KB main_ram (64 BRAM36)
//                        64 KB ramdisk (16 BRAM36, fs_fpga.hex)
//                        320x240 12-bit vga_ctrl (36 BRAM36)
//                        Total ~116 / 135 BRAM36 (85.9%)
// ============================================================================

module spark_nexys_a7_top #(
    parameter bit SIM_BYPASS_MMCM = 1'b0,
    parameter     INIT_FILE       = "sw/bootrom/bootrom.hex",
    parameter     RAM_INIT_FILE   = "sw/xv6/kernel.hex",
    parameter     DISK_INIT_FILE  = "sw/xv6/fs_fpga.hex"
) (
    input  logic       clk_100mhz,
    input  logic       cpu_resetn,
    input  logic       uart_rx,
    output logic       uart_tx,
    output logic [3:0] vga_r,
    output logic [3:0] vga_g,
    output logic [3:0] vga_b,
    output logic       vga_hs,
    output logic       vga_vs,
    output logic [7:0] led
);

    // ========================================================================
    // 1. Clock Generation (MMCME2_BASE + BUFG, or direct bypass in simulation)
    // ========================================================================
    logic clk_sys;
    logic clk_vga;
    logic mmcm_locked;

    generate
        if (SIM_BYPASS_MMCM) begin : gen_sim_clk
            logic vga_div_q;
            always_ff @(posedge clk_100mhz or negedge cpu_resetn) begin
                if (!cpu_resetn) vga_div_q <= 1'b0;
                else             vga_div_q <= ~vga_div_q;
            end
            assign clk_sys     = clk_100mhz;
            assign clk_vga     = vga_div_q;
            assign mmcm_locked = 1'b1;
        end else begin : gen_mmcm_clk
            logic clk_fb_raw, clk_fb_buf;
            logic clk_sys_raw, clk_vga_raw;

            MMCME2_BASE #(
                .BANDWIDTH          ("OPTIMIZED"),
                .CLKFBOUT_MULT_F    (10.0),
                .CLKFBOUT_PHASE     (0.0),
                .CLKIN1_PERIOD      (10.0),
                .CLKOUT0_DIVIDE_F   (20.0), // 1000 / 20 = 50.00 MHz clk_sys
                .CLKOUT1_DIVIDE     (40),   // 1000 / 40 = 25.00 MHz clk_vga
                .DIVCLK_DIVIDE      (1),
                .STARTUP_WAIT       ("FALSE")
            ) u_mmcm (
                .CLKIN1   (clk_100mhz),
                .CLKFBIN  (clk_fb_buf),
                .CLKFBOUT (clk_fb_raw),
                .CLKOUT0  (clk_sys_raw),
                .CLKOUT1  (clk_vga_raw),
                .LOCKED   (mmcm_locked),
                .PWRDWN   (1'b0),
                .RST      (~cpu_resetn),
                .CLKFBOUTB(),
                .CLKOUT0B (),
                .CLKOUT1B (),
                .CLKOUT2  (),
                .CLKOUT2B (),
                .CLKOUT3  (),
                .CLKOUT3B (),
                .CLKOUT4  (),
                .CLKOUT5  (),
                .CLKOUT6  ()
            );

            BUFG u_bufg_fb  (.I(clk_fb_raw),  .O(clk_fb_buf));
            BUFG u_bufg_sys (.I(clk_sys_raw), .O(clk_sys));
            BUFG u_bufg_vga (.I(clk_vga_raw), .O(clk_vga));
        end
    endgenerate

    // ========================================================================
    // 2. 2-FF Active-Low Reset Synchronizers (clk_sys and clk_vga)
    // ========================================================================
    wire async_rst_n = cpu_resetn & mmcm_locked;

    (* ASYNC_REG = "TRUE" *) logic [1:0] rst_sys_sync_q;
    always_ff @(posedge clk_sys or negedge async_rst_n) begin
        if (!async_rst_n) rst_sys_sync_q <= 2'b00;
        else              rst_sys_sync_q <= {rst_sys_sync_q[0], 1'b1};
    end
    wire rst_sys_n = rst_sys_sync_q[1];

    // Note: clk_vga reset synchronizer reserved cleanly for future CDC extensions
    (* ASYNC_REG = "TRUE" *) logic [1:0] rst_vga_sync_q;
    always_ff @(posedge clk_vga or negedge async_rst_n) begin
        if (!async_rst_n) rst_vga_sync_q <= 2'b00;
        else              rst_vga_sync_q <= {rst_vga_sync_q[0], 1'b1};
    end

    // ========================================================================
    // 3. 2-FF External UART RX Synchronizer into clk_sys
    // ========================================================================
    (* ASYNC_REG = "TRUE" *) logic [1:0] uart_rx_sync_q;
    always_ff @(posedge clk_sys or negedge rst_sys_n) begin
        if (!rst_sys_n) uart_rx_sync_q <= 2'b11; // Idle high
        else            uart_rx_sync_q <= {uart_rx_sync_q[0], uart_rx};
    end
    wire uart_rx_synced = uart_rx_sync_q[1];

    // ========================================================================
    // 4. SPARK Unified SoC Instance (Stage A, 64 KB FPGA RAMDisk)
    // ========================================================================
    logic [31:0] dbg_pc;
    logic [31:0] dbg_instr;
    logic [31:0] dbg_wb_data;
    logic        dbg_reg_write;
    logic        vga_display_on;
    logic        pim_busy;
    logic        pim_irq;
    logic        dbg_paging_on;
    logic        dbg_smode;

    spark_soc_top #(
        .RESET_ADDR     (32'h0000_0000),
        .MEM_DEPTH      (2048),
        .INIT_FILE      (INIT_FILE),
        .RAM_DEPTH      (65536),          // 256 KB = 64 BRAM36
        .RAM_INIT_FILE  (RAM_INIT_FILE),
        .RAMDISK_DEPTH  (16384),          // 64 KB  = 16 BRAM36
        .DISK_INIT_FILE (DISK_INIT_FILE)
    ) u_soc (
        .clk            (clk_sys),
        .pixel_clk      (clk_vga),
        .rst_n          (rst_sys_n),
        .uart_tx        (uart_tx),
        .uart_rx        (uart_rx_synced),
        .mouse_x        (10'd160),
        .mouse_y        (9'd120),
        .mouse_btn      (3'b000),
        .vga_hsync      (vga_hs),
        .vga_vsync      (vga_vs),
        .vga_display_on (vga_display_on),
        .vga_r          (vga_r),
        .vga_g          (vga_g),
        .vga_b          (vga_b),
        .dbg_pc         (dbg_pc),
        .dbg_instr      (dbg_instr),
        .dbg_wb_data    (dbg_wb_data),
        .dbg_reg_write  (dbg_reg_write),
        .pim_busy       (pim_busy),
        .pim_irq        (pim_irq),
        .dbg_paging_on  (dbg_paging_on),
        .dbg_smode      (dbg_smode)
    );

    // ========================================================================
    // 5. Board Status LEDs (Active-High)
    // ========================================================================
    logic [25:0] heartbeat_cnt_q;
    logic [19:0] uart_act_cnt_q;
    logic        vga_vs_prev_q;
    logic [19:0] vsync_act_cnt_q;

    always_ff @(posedge clk_sys or negedge rst_sys_n) begin
        if (!rst_sys_n) begin
            heartbeat_cnt_q <= 26'd0;
            uart_act_cnt_q  <= 20'd0;
            vga_vs_prev_q   <= 1'b1;
            vsync_act_cnt_q <= 20'd0;
        end else begin
            heartbeat_cnt_q <= heartbeat_cnt_q + 26'd1;

            if (!uart_tx) uart_act_cnt_q <= 20'hFFFFF;
            else if (uart_act_cnt_q != 20'd0) uart_act_cnt_q <= uart_act_cnt_q - 20'd1;

            vga_vs_prev_q <= vga_vs;
            if (vga_vs_prev_q && !vga_vs) vsync_act_cnt_q <= 20'hFFFFF;
            else if (vsync_act_cnt_q != 20'd0) vsync_act_cnt_q <= vsync_act_cnt_q - 20'd1;
        end
    end

    assign led[0] = mmcm_locked;
    assign led[1] = heartbeat_cnt_q[24];          // ~1.5 Hz blink at 50 MHz
    assign led[2] = dbg_paging_on;                // satp[31] Sv32 enabled
    assign led[3] = dbg_smode;                    // Supervisor mode active
    assign led[4] = (uart_act_cnt_q != 20'd0);    // UART TX activity pulse
    assign led[5] = (vsync_act_cnt_q != 20'd0);   // VGA VSync pulse
    assign led[6] = pim_busy;                     // PIM accelerator busy
    assign led[7] = rst_sys_n;                    // System reset released

    logic _unused_nexys;
    assign _unused_nexys = &{1'b0,
        rst_vga_sync_q[1], vga_display_on, pim_irq,
        dbg_pc, dbg_instr, dbg_wb_data, dbg_reg_write};

endmodule
