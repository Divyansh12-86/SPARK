// ============================================================================
// File:        dcache.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: L1 Data Cache (4-Way Set-Associative, 4 KB, Write-Back, Write-Allocate).
//              Refactored with 1D LUTRAM arrays (no async reset on data/tag)
//              and uncacheable MMIO bypass (only 0x8000_0000-0x8FFF_FFFF cached).
// ============================================================================

module dcache (
    input  logic        clk,
    input  logic        rst_n,

    // CPU Interface
    input  logic        req_valid,
    input  logic        we,             // 1 = write, 0 = read
    input  logic [2:0]  funct3,         // Access width & sign (SB, SH, SW, LB, LH, LW, etc.)
    input  logic [31:0] addr,
    input  logic [31:0] wdata,
    output logic [31:0] rdata,
    output logic        hit,
    output logic        stall,

    // Bus / Main Memory Interface
    output logic        mem_req,
    output logic        mem_we,         // 1 = write-back, 0 = refill
    output logic [31:0] mem_addr,
    output logic [31:0] mem_wdata,
    input  logic [31:0] mem_rdata,
    input  logic        mem_valid,
    input  logic        mem_ready,

    // Cache Coherence Flush Port (Clean + Invalidate all dirty lines)
    input  logic        flush_req,
    output logic        flush_done
);

    localparam int NUM_SETS = 32;
    localparam int NUM_WAYS = 4;

    wire [4:0]  set_idx     = addr[9:5];
    wire [21:0] tag         = addr[31:10];
    wire [2:0]  word_offset = addr[4:2];
    wire [1:0]  byte_offset = addr[1:0];

    // Only Main RAM (0x8000_0000 - 0x8FFF_FFFF) is cacheable; all peripherals bypass
    wire is_mmio = (addr[31:28] != 4'h8);

    // Control bit vectors (small FFs)
    logic [NUM_SETS*NUM_WAYS-1:0] valid_bits;
    logic [NUM_SETS*NUM_WAYS-1:0] dirty_bits;
    logic [1:0]                   replace_ptr [0:NUM_SETS-1];

    // Per-way 1D LUTRAM arrays (1 read port + 1 write port per way for clean Vivado RAM inference)
    logic [NUM_WAYS-1:0] way_hit;
    logic [21:0]         way_tag_rdata  [0:NUM_WAYS-1];
    logic [31:0]         way_data_rdata [0:NUM_WAYS-1];

    // FSM States
    typedef enum logic [2:0] {
        IDLE        = 3'b000,
        WRITEBACK   = 3'b001,
        REFILL      = 3'b010,
        MMIO_WAIT   = 3'b011,
        FINISH      = 3'b100,
        FLUSH_SCAN  = 3'b101,
        FLUSH_WB    = 3'b110,
        FLUSH_DONE  = 3'b111
    } state_t;

    state_t state;
    logic [2:0]  burst_cnt;
    logic [1:0]  victim_way;
    logic [31:0] mmio_rdata_q;
    logic        mmio_done_q;
    logic [4:0]  flush_set_q;
    logic [1:0]  flush_way_q;

    assign flush_done = (state == FLUSH_DONE);

    wire cache_hit = (state == IDLE) && (|way_hit) && req_valid && (!is_mmio);
    assign hit     = cache_hit;

    // Single shared read address & write control across per-way arrays
    logic [7:0]          data_rd_addr;
    logic [NUM_WAYS-1:0] data_wr_en;
    logic [7:0]          data_wr_addr;
    logic [31:0]         data_wr_val;
    logic [NUM_WAYS-1:0] tag_wr_en;
    logic [31:0]         raw_cache_word;

    wire [4:0] rd_set = (state == FLUSH_SCAN || state == FLUSH_WB) ? flush_set_q : set_idx;

    always_comb begin
        if (state == FLUSH_SCAN) begin
            data_rd_addr = {flush_set_q, 3'd0};
        end else if (state == FLUSH_WB) begin
            data_rd_addr = {flush_set_q, burst_cnt + 3'd1};
        end else if (state == WRITEBACK) begin
            data_rd_addr = {set_idx, burst_cnt + 3'd1};
        end else if (state == IDLE && req_valid && !is_mmio && !cache_hit) begin
            data_rd_addr = {set_idx, 3'd0};
        end else begin
            data_rd_addr = {set_idx, word_offset};
        end

        data_wr_en   = '0;
        data_wr_addr = {set_idx, word_offset};
        data_wr_val  = 32'b0;
        tag_wr_en    = '0;

        if (state == IDLE && req_valid && !is_mmio && cache_hit && we) begin
            data_wr_en   = way_hit;
            data_wr_addr = {set_idx, word_offset};
            data_wr_val  = apply_store(raw_cache_word, wdata, funct3, byte_offset);
        end else if (state == REFILL && mem_valid) begin
            data_wr_en[victim_way] = 1'b1;
            data_wr_addr           = {set_idx, burst_cnt};
            data_wr_val            = (we && (burst_cnt == word_offset)) ?
                                     apply_store(mem_rdata, wdata, funct3, byte_offset) : mem_rdata;
            if (burst_cnt == 3'd7) begin
                tag_wr_en[victim_way] = 1'b1;
            end
        end
    end

    genvar gw;
    generate
        for (gw = 0; gw < NUM_WAYS; gw++) begin : gen_way
            (* ram_style = "distributed" *) logic [21:0] way_tag  [0:NUM_SETS-1];
            (* ram_style = "distributed" *) logic [31:0] way_data [0:NUM_SETS*8-1];

            always_ff @(posedge clk) begin
                if (tag_wr_en[gw]) begin
                    way_tag[set_idx] <= tag;
                end
                if (data_wr_en[gw]) begin
                    way_data[data_wr_addr] <= data_wr_val;
                end
            end

            assign way_tag_rdata[gw]  = way_tag[rd_set];
            assign way_data_rdata[gw] = way_data[data_rd_addr];
            assign way_hit[gw]        = valid_bits[{set_idx, gw[1:0]}] && (way_tag_rdata[gw] == tag);
        end
    endgenerate

    // Word read multiplexer (cache hit vs MMIO bypass)
    always_comb begin
        raw_cache_word = 32'b0;
        if (is_mmio && mmio_done_q) begin
            raw_cache_word = mmio_rdata_q;
        end else begin
            for (int w = 0; w < NUM_WAYS; w++) begin
                if (way_hit[w]) begin
                    raw_cache_word = way_data_rdata[w];
                end
            end
        end
    end

    // Format read data based on funct3 (LB, LH, LW, LBU, LHU)
    // Note: MMIO peripherals (e.g. 16550 UART at 0x1000_0005) place byte registers in bits [7:0]
    logic [7:0]  sel_byte;
    logic [15:0] sel_half;
    wire  [1:0]  eff_boff = is_mmio ? 2'b00 : byte_offset;
    always_comb begin
        sel_byte = raw_cache_word[eff_boff*8 +: 8];
        sel_half = eff_boff[1] ? raw_cache_word[31:16] : raw_cache_word[15:0];

        case (funct3)
            3'b000:  rdata = {{24{sel_byte[7]}}, sel_byte}; // LB
            3'b001:  rdata = {{16{sel_half[15]}}, sel_half}; // LH
            3'b010:  rdata = raw_cache_word;                // LW
            3'b100:  rdata = {24'b0, sel_byte};             // LBU
            3'b101:  rdata = {16'b0, sel_half};             // LHU
            default: rdata = raw_cache_word;
        endcase
    end

    assign stall = req_valid && (is_mmio ? !mmio_done_q : !cache_hit);

    function automatic logic [31:0] apply_store(
        input logic [31:0] orig,
        input logic [31:0] val,
        input logic [2:0]  f3,
        input logic [1:0]  boff
    );
        logic [31:0] res;
        res = orig;
        case (f3)
            3'b000: res[boff*8 +: 8] = val[7:0]; // SB
            3'b001: begin                        // SH
                if (boff[1]) res[31:16] = val[15:0];
                else         res[15:0]  = val[15:0];
            end
            default: res = val;                  // SW
        endcase
        return res;
    endfunction

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state        <= IDLE;
            mem_req      <= 1'b0;
            mem_we       <= 1'b0;
            mem_addr     <= 32'b0;
            mem_wdata    <= 32'b0;
            burst_cnt    <= 3'b0;
            victim_way   <= 2'b0;
            mmio_rdata_q <= 32'b0;
            mmio_done_q  <= 1'b0;
            flush_set_q  <= 5'd0;
            flush_way_q  <= 2'd0;
            valid_bits   <= '0;
            dirty_bits   <= '0;
            for (int s = 0; s < NUM_SETS; s++) begin
                replace_ptr[s] <= 2'b0;
            end
        end else begin
            mmio_done_q <= 1'b0;
            case (state)
                IDLE: begin
                    mem_req <= 1'b0;
                    if (flush_req) begin
                        flush_set_q <= 5'd0;
                        flush_way_q <= 2'd0;
                        state       <= FLUSH_SCAN;
                    end else if (req_valid) begin
                        if (is_mmio) begin
                            mem_req   <= 1'b1;
                            mem_we    <= we;
                            mem_addr  <= addr;
                            mem_wdata <= wdata;
                            state     <= MMIO_WAIT;
                        end else if (cache_hit) begin
                            if (we) begin
                                for (int w = 0; w < NUM_WAYS; w++) begin
                                    if (way_hit[w]) begin
                                        dirty_bits[{set_idx, w[1:0]}] <= 1'b1;
                                    end
                                end
                            end
                        end else begin
                            logic [1:0] vway;
                            logic [6:0] vslot;
                            vway       = replace_ptr[set_idx];
                            vslot      = {set_idx, vway};
                            victim_way <= vway;
                            if (valid_bits[vslot] && dirty_bits[vslot]) begin
                                state     <= WRITEBACK;
                                mem_req   <= 1'b1;
                                mem_we    <= 1'b1;
                                mem_addr  <= {way_tag_rdata[vway], set_idx, 5'b0};
                                mem_wdata <= way_data_rdata[vway];
                                burst_cnt <= 3'b0;
                            end else begin
                                state     <= REFILL;
                                mem_req   <= 1'b1;
                                mem_we    <= 1'b0;
                                mem_addr  <= {addr[31:5], 5'b0};
                                burst_cnt <= 3'b0;
                            end
                        end
                    end
                end

                WRITEBACK: begin
                    if (mem_ready) begin
                        if (burst_cnt == 3'd7) begin
                            state     <= REFILL;
                            mem_we    <= 1'b0;
                            mem_addr  <= {addr[31:5], 5'b0};
                            burst_cnt <= 3'b0;
                        end else begin
                            burst_cnt <= burst_cnt + 3'd1;
                            mem_addr  <= mem_addr + 32'd4;
                            mem_wdata <= way_data_rdata[victim_way];
                        end
                    end
                end

                REFILL: begin
                    if (mem_valid) begin
                        logic [6:0] vslot;
                        vslot = {set_idx, victim_way};

                        if (burst_cnt == 3'd7) begin
                            mem_req              <= 1'b0;
                            valid_bits[vslot]    <= 1'b1;
                            dirty_bits[vslot]    <= we;
                            replace_ptr[set_idx] <= replace_ptr[set_idx] + 2'd1;
                            state                <= FINISH;
                        end else begin
                            burst_cnt <= burst_cnt + 3'd1;
                            mem_addr  <= mem_addr + 32'd4;
                        end
                    end
                end

                MMIO_WAIT: begin
                    if (mem_ready || mem_valid) begin
                        mem_req      <= 1'b0;
                        mmio_rdata_q <= mem_rdata;
                        mmio_done_q  <= 1'b1;
                        state        <= FINISH;
                    end
                end

                FINISH: begin
                    state <= IDLE;
                end

                FLUSH_SCAN: begin
                    logic [6:0] fslot;
                    fslot = {flush_set_q, flush_way_q};
                    if (valid_bits[fslot] && dirty_bits[fslot]) begin
                        state      <= FLUSH_WB;
                        mem_req    <= 1'b1;
                        mem_we     <= 1'b1;
                        mem_addr   <= {way_tag_rdata[flush_way_q], flush_set_q, 5'b0};
                        mem_wdata  <= way_data_rdata[flush_way_q];
                        burst_cnt  <= 3'b0;
                    end else begin
                        valid_bits[fslot] <= 1'b0;
                        dirty_bits[fslot] <= 1'b0;
                        if (flush_way_q == 2'd3) begin
                            flush_way_q <= 2'd0;
                            if (flush_set_q == 5'd31) state <= FLUSH_DONE;
                            else flush_set_q <= flush_set_q + 5'd1;
                        end else begin
                            flush_way_q <= flush_way_q + 2'd1;
                        end
                    end
                end

                FLUSH_WB: begin
                    if (mem_ready) begin
                        if (burst_cnt == 3'd7) begin
                            logic [6:0] fslot;
                            fslot = {flush_set_q, flush_way_q};
                            mem_req           <= 1'b0;
                            mem_we            <= 1'b0;
                            valid_bits[fslot] <= 1'b0;
                            dirty_bits[fslot] <= 1'b0;
                            if (flush_way_q == 2'd3) begin
                                flush_way_q <= 2'd0;
                                if (flush_set_q == 5'd31) state <= FLUSH_DONE;
                                else begin
                                    flush_set_q <= flush_set_q + 5'd1;
                                    state       <= FLUSH_SCAN;
                                end
                            end else begin
                                flush_way_q <= flush_way_q + 2'd1;
                                state       <= FLUSH_SCAN;
                            end
                        end else begin
                            burst_cnt <= burst_cnt + 3'd1;
                            mem_addr  <= mem_addr + 32'd4;
                            mem_wdata <= way_data_rdata[flush_way_q];
                        end
                    end
                end

                FLUSH_DONE: begin
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
