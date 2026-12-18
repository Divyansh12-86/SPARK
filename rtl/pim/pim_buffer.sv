// ============================================================================
// File:        pim_buffer.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Dual-Ported 256-bit Wide Near-Memory Scratchpad SRAM Buffer.
//
//              Capacity: 64 lines x 256 bits = 2048 Bytes (2 KB).
//              Can hold 512 single-precision 32-bit words / integers.
//
//              Refactored into 8 independent 1D synchronous BRAM banks (1 per
//              32-bit SIMD lane) with single-process write arbitration so Vivado
//              infers Block RAM with zero multi-driven nets.
// ============================================================================

module pim_buffer
#(
    parameter int DEPTH = 64,          // 64 lines = 2KB
    parameter int ADDR_WIDTH = 6       // $clog2(64) = 6
) (
    input  logic                     clk,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                     rst_n,
    /* verilator lint_on UNUSEDSIGNAL */

    // ------------------------------------------------------------------------
    // Port A: SIMD Compute Engine Interface (256-bit wide)
    // ------------------------------------------------------------------------
    input  logic                     porta_en,
    input  logic                     porta_we,
    input  logic [ADDR_WIDTH-1:0]    porta_addr,
    input  logic [7:0][31:0]         porta_wdata,
    output logic [7:0][31:0]         porta_rdata,

    // ------------------------------------------------------------------------
    // Port B: SoC Bus / DMA / Refill Interface (32-bit word interface)
    //         Address format: [ADDR_WIDTH-1:0] line_addr, [2:0] word_idx
    // ------------------------------------------------------------------------
    input  logic                     portb_en,
    input  logic                     portb_we,
    input  logic [ADDR_WIDTH+2:0]    portb_addr, // 6 bits line + 3 bits word = 9 bits
    input  logic [31:0]              portb_wdata,
    output logic [31:0]              portb_rdata
);

    wire [ADDR_WIDTH-1:0] portb_line = portb_addr[ADDR_WIDTH+2:3];
    wire [2:0]            portb_word = portb_addr[2:0];

    logic [2:0]        portb_word_q;
    logic [7:0][31:0]  lane_b_rdata;

    always_ff @(posedge clk) begin
        if (portb_en) begin
            portb_word_q <= portb_word;
        end
    end

    assign portb_rdata = lane_b_rdata[portb_word_q];

    // 8 parallel 1D synchronous BRAM banks (one 32-bit bank per SIMD lane)
    genvar g;
    generate
        for (g = 0; g < 8; g++) begin : gen_bank
            (* ram_style = "block" *) logic [31:0] bank_mem [0:DEPTH-1];
            logic [31:0] wdata_a_g;
            assign wdata_a_g = porta_wdata[g];

            always_ff @(posedge clk) begin
                // Port A (SIMD) write takes priority over Port B (Bus) write
                if (porta_en && porta_we) begin
                    bank_mem[porta_addr] <= wdata_a_g;
                    porta_rdata[g]       <= wdata_a_g;
                end else if (portb_en && portb_we && (portb_word == g[2:0])) begin
                    bank_mem[portb_line] <= portb_wdata;
                end

                // Port A synchronous read
                if (porta_en && !porta_we) begin
                    porta_rdata[g] <= bank_mem[porta_addr];
                end

                // Port B synchronous read
                if (portb_en) begin
                    if (portb_we && (portb_word == g[2:0])) begin
                        lane_b_rdata[g] <= portb_wdata;
                    end else begin
                        lane_b_rdata[g] <= bank_mem[portb_line];
                    end
                end
            end
        end
    endgenerate

endmodule
