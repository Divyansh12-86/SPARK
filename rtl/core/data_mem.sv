// ============================================================================
// File:        data_mem.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Data Memory with byte, halfword, and word access for RV32I.
//
//              Single-cycle Harvard architecture data memory.
//              Combinational read: outputs read_data combinationally when mem_read=1.
//              Synchronous write: writes on rising clock edge when mem_write=1.
//              Supports LB, LH, LW, LBU, LHU (Loads) and SB, SH, SW (Stores).
// ============================================================================

module data_mem #(
    parameter int DEPTH = 1024  // Number of 32-bit words (4 KB)
) (
    input  logic        clk,
    input  logic        mem_read,
    input  logic        mem_write,
    input  logic [2:0]  funct3,      // Specifies access size (byte, half, word, signed/unsigned)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] addr,        // Byte address
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] write_data,  // Data to store
    output logic [31:0] read_data    // Loaded data out
);

    localparam int ADDR_BITS = $clog2(DEPTH);

    // 4 independent 1D byte-lane LUTRAMs for precise byte-level writing & combinational read
    (* ram_style = "distributed" *) logic [7:0] mem_b0 [0:DEPTH-1];
    (* ram_style = "distributed" *) logic [7:0] mem_b1 [0:DEPTH-1];
    (* ram_style = "distributed" *) logic [7:0] mem_b2 [0:DEPTH-1];
    (* ram_style = "distributed" *) logic [7:0] mem_b3 [0:DEPTH-1];

    wire [ADDR_BITS-1:0] word_addr   = addr[ADDR_BITS+1:2];
    wire [1:0]           byte_offset = addr[1:0];
    wire                 half_offset = addr[1];

    // ------------------------------------------------------------------------
    // Synchronous Writes (SB, SH, SW)
    // ------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (mem_write) begin
            case (funct3)
                3'b000: begin // SB - Store Byte
                    case (byte_offset)
                        2'b00: mem_b0[word_addr] <= write_data[7:0];
                        2'b01: mem_b1[word_addr] <= write_data[7:0];
                        2'b10: mem_b2[word_addr] <= write_data[7:0];
                        2'b11: mem_b3[word_addr] <= write_data[7:0];
                    endcase
                end
                3'b001: begin // SH - Store Halfword (16 bits)
                    if (!half_offset) begin
                        mem_b0[word_addr] <= write_data[7:0];
                        mem_b1[word_addr] <= write_data[15:8];
                    end else begin
                        mem_b2[word_addr] <= write_data[7:0];
                        mem_b3[word_addr] <= write_data[15:8];
                    end
                end
                3'b010: begin // SW - Store Word (32 bits)
                    mem_b0[word_addr] <= write_data[7:0];
                    mem_b1[word_addr] <= write_data[15:8];
                    mem_b2[word_addr] <= write_data[23:16];
                    mem_b3[word_addr] <= write_data[31:24];
                end
                default: ;
            endcase
        end
    end

    // ------------------------------------------------------------------------
    // Combinational Reads (LB, LH, LW, LBU, LHU)
    // ------------------------------------------------------------------------
    logic [7:0]  b0_r, b1_r, b2_r, b3_r;
    logic [7:0]  read_byte;
    logic [15:0] read_half;
    logic [31:0] read_word;

    always_comb begin
        b0_r = mem_b0[word_addr];
        b1_r = mem_b1[word_addr];
        b2_r = mem_b2[word_addr];
        b3_r = mem_b3[word_addr];

        case (byte_offset)
            2'b00: read_byte = b0_r;
            2'b01: read_byte = b1_r;
            2'b10: read_byte = b2_r;
            2'b11: read_byte = b3_r;
        endcase
        read_half = half_offset ? {b3_r, b2_r} : {b1_r, b0_r};
        read_word = {b3_r, b2_r, b1_r, b0_r};

        if (mem_read) begin
            case (funct3)
                3'b000:  read_data = {{24{read_byte[7]}}, read_byte}; // LB  (signed byte)
                3'b001:  read_data = {{16{read_half[15]}}, read_half}; // LH  (signed halfword)
                3'b010:  read_data = read_word;                       // LW  (word)
                3'b100:  read_data = {24'b0, read_byte};              // LBU (unsigned byte)
                3'b101:  read_data = {16'b0, read_half};              // LHU (unsigned halfword)
                default: read_data = 32'b0;
            endcase
        end else begin
            read_data = 32'b0;
        end
    end

endmodule
