// ============================================================================
// File:        ramdisk.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Memory-Mapped Block Storage Device / RAMDisk Controller.
//              Provides persistent root filesystem storage for xv6.
//              Base Address: 0x4000_0000
//              Refactored for synchronous 1-cycle BRAM inference in Vivado.
// ============================================================================

module ramdisk #(
    parameter int    SECTOR_SIZE = 512,
    parameter int    NUM_SECTORS = 512, // 256 KB default filesystem
    parameter        INIT_FILE   = ""
) (
    input  logic        clk,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        rst_n,
    /* verilator lint_on UNUSEDSIGNAL */

    // Bus Interconnect Interface
    input  logic        cs,
    input  logic        read_en,
    input  logic        write_en,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] write_data,
    output logic [31:0] read_data
);

    localparam int TOTAL_WORDS = (SECTOR_SIZE * NUM_SECTORS) / 4;
    localparam int ADDR_BITS   = $clog2(TOTAL_WORDS);

    // 1D Synchronous Block RAM array (word-addressable)
    (* ram_style = "block" *) logic [31:0] disk_mem [0:TOTAL_WORDS-1];

    wire [ADDR_BITS-1:0] word_idx = addr[ADDR_BITS+1:2];

    // Preload filesystem image if provided
    initial begin
        if (INIT_FILE != "") begin
            $readmemh(INIT_FILE, disk_mem);
        end
    end

    // Synchronous Write & Synchronous 1-Cycle Read
    always_ff @(posedge clk) begin
        if (cs && write_en) begin
            disk_mem[word_idx] <= write_data;
        end
        if (cs && read_en) begin
            read_data <= disk_mem[word_idx];
        end else begin
            read_data <= 32'b0;
        end
    end

endmodule
