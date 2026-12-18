// ============================================================================
// File:        main_ram.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Main System RAM Subsystem (Mapped at 0x8000_0000).
//              Provides dual-ported synchronous BRAM access:
//                - Port A: Data Memory access via SoC Bus (Loads/Stores)
//                - Port B: Instruction Fetch access (Kernel code execution)
//              Supports sub-word writes (SB, SH, SW) and pre-loading kernel images.
// ============================================================================

module main_ram #(
    parameter int    DEPTH     = 65536, // 64K words = 256 KB RAM default
    parameter        INIT_FILE = ""
) (
    input  logic        clk,
    input  logic        rst_n,

    // ------------------------------------------------------------------------
    // Port A: Bus Slave Interface (CPU Data Loads / Stores)
    // ------------------------------------------------------------------------
    input  logic        bus_cs,
    input  logic        bus_re,
    input  logic        bus_we,
    input  logic [2:0]  bus_funct3,      // SB, SH, SW, LB, LH, LW, LBU, LHU
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] bus_addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] bus_wdata,
    output logic [31:0] bus_rdata,

    // ------------------------------------------------------------------------
    // Port B: Direct Instruction Fetch Interface (CPU IF Stage)
    // ------------------------------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0] instr_addr,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [31:0] instr_rdata
);

    localparam int ADDR_BITS = $clog2(DEPTH);

    // 4 independent 1D byte-lane Block RAMs for True Dual-Port BRAM inference
    (* ram_style = "block" *) logic [7:0] ram_b0 [0:DEPTH-1];
    (* ram_style = "block" *) logic [7:0] ram_b1 [0:DEPTH-1];
    (* ram_style = "block" *) logic [7:0] ram_b2 [0:DEPTH-1];
    (* ram_style = "block" *) logic [7:0] ram_b3 [0:DEPTH-1];

    wire [ADDR_BITS-1:0] data_word_idx  = bus_addr[ADDR_BITS+1:2];
    wire [1:0]           byte_offset    = bus_addr[1:0];
    wire                 half_offset    = bus_addr[1];
    wire [ADDR_BITS-1:0] instr_word_idx = instr_addr[ADDR_BITS+1:2];

    // Preload kernel image if specified
    // Note: Keep simulation-only temp_mem split outside synthesis if needed
    initial begin
        if (INIT_FILE != "") begin : init_blk
            logic [31:0] temp_mem [0:DEPTH-1];
            $readmemh(INIT_FILE, temp_mem);
            for (int i = 0; i < DEPTH; i++) begin
                ram_b0[i] = temp_mem[i][7:0];
                ram_b1[i] = temp_mem[i][15:8];
                ram_b2[i] = temp_mem[i][23:16];
                ram_b3[i] = temp_mem[i][31:24];
            end
        end
    end

    // Byte-lane write enables
    wire we_b0 = bus_cs && bus_we && ((bus_funct3 == 3'b010) ||
                 (bus_funct3 == 3'b001 && !half_offset) ||
                 (bus_funct3 == 3'b000 && byte_offset == 2'b00));
    wire we_b1 = bus_cs && bus_we && ((bus_funct3 == 3'b010) ||
                 (bus_funct3 == 3'b001 && !half_offset) ||
                 (bus_funct3 == 3'b000 && byte_offset == 2'b01));
    wire we_b2 = bus_cs && bus_we && ((bus_funct3 == 3'b010) ||
                 (bus_funct3 == 3'b001 && half_offset) ||
                 (bus_funct3 == 3'b000 && byte_offset == 2'b10));
    wire we_b3 = bus_cs && bus_we && ((bus_funct3 == 3'b010) ||
                 (bus_funct3 == 3'b001 && half_offset) ||
                 (bus_funct3 == 3'b000 && byte_offset == 2'b11));

    wire [7:0] wdata_b0 = bus_wdata[7:0];
    wire [7:0] wdata_b1 = (bus_funct3 == 3'b000) ? bus_wdata[7:0] : bus_wdata[15:8];
    wire [7:0] wdata_b2 = (bus_funct3 == 3'b010) ? bus_wdata[23:16] : bus_wdata[7:0];
    wire [7:0] wdata_b3 = (bus_funct3 == 3'b010) ? bus_wdata[31:24] :
                          (bus_funct3 == 3'b001) ? bus_wdata[15:8]  : bus_wdata[7:0];

    logic [7:0] rdata_b0, rdata_b1, rdata_b2, rdata_b3;
    logic [7:0] idata_b0, idata_b1, idata_b2, idata_b3;

    // Registered control for formatting Port A read data
    logic        bus_re_q;
    logic [2:0]  bus_funct3_q;
    logic [1:0]  byte_offset_q;
    logic        half_offset_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            bus_re_q      <= 1'b0;
            bus_funct3_q  <= 3'b010;
            byte_offset_q <= 2'b00;
            half_offset_q <= 1'b0;
        end else begin
            bus_re_q      <= bus_cs && bus_re;
            bus_funct3_q  <= bus_funct3;
            byte_offset_q <= byte_offset;
            half_offset_q <= half_offset;
        end
    end

    // Port A Synchronous Write & Synchronous Read
    always_ff @(posedge clk) begin
        if (we_b0) ram_b0[data_word_idx] <= wdata_b0;
        if (we_b1) ram_b1[data_word_idx] <= wdata_b1;
        if (we_b2) ram_b2[data_word_idx] <= wdata_b2;
        if (we_b3) ram_b3[data_word_idx] <= wdata_b3;

        rdata_b0 <= ram_b0[data_word_idx];
        rdata_b1 <= ram_b1[data_word_idx];
        rdata_b2 <= ram_b2[data_word_idx];
        rdata_b3 <= ram_b3[data_word_idx];
    end

    // Port B Synchronous Instruction Fetch Read
    always_ff @(posedge clk) begin
        idata_b0 <= ram_b0[instr_word_idx];
        idata_b1 <= ram_b1[instr_word_idx];
        idata_b2 <= ram_b2[instr_word_idx];
        idata_b3 <= ram_b3[instr_word_idx];
    end

    assign instr_rdata = {idata_b3, idata_b2, idata_b1, idata_b0};

    // Port A Read Data Formatting (LB, LH, LW, LBU, LHU)
    logic [7:0]  read_byte;
    logic [15:0] read_half;
    logic [31:0] read_word;

    always_comb begin
        read_word = {rdata_b3, rdata_b2, rdata_b1, rdata_b0};
        case (byte_offset_q)
            2'b00: read_byte = rdata_b0;
            2'b01: read_byte = rdata_b1;
            2'b10: read_byte = rdata_b2;
            2'b11: read_byte = rdata_b3;
        endcase
        read_half = half_offset_q ? {rdata_b3, rdata_b2} : {rdata_b1, rdata_b0};

        if (bus_re_q) begin
            case (bus_funct3_q)
                3'b000:  bus_rdata = {{24{read_byte[7]}}, read_byte};
                3'b001:  bus_rdata = {{16{read_half[15]}}, read_half};
                3'b010:  bus_rdata = read_word;
                3'b100:  bus_rdata = {24'b0, read_byte};
                3'b101:  bus_rdata = {16'b0, read_half};
                default: bus_rdata = read_word;
            endcase
        end else begin
            bus_rdata = 32'b0;
        end
    end

endmodule
