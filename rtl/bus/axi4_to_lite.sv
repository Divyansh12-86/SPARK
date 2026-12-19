// ============================================================================
// File:        axi4_to_lite.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: AXI4 Slave to SPARK Synchronous MMIO Peripheral Bus Bridge.
//              Supports single-beat and INCR multi-beat AXI4 reads/writes,
//              registering peripheral bus_rdata cleanly before asserting RVALID.
// ============================================================================

module axi4_to_lite
    import axi4_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,

    // AXI4 Slave Interface
    input  logic        s_awvalid,
    output logic        s_awready,
    input  axi4_aw_t    s_aw,

    input  logic        s_wvalid,
    output logic        s_wready,
    input  axi4_w_t     s_w,

    output logic        s_bvalid,
    input  logic        s_bready,
    output axi4_b_t     s_b,

    input  logic        s_arvalid,
    output logic        s_arready,
    input  axi4_ar_t    s_ar,

    output logic        s_rvalid,
    input  logic        s_rready,
    output axi4_r_t     s_r,

    // SPARK Peripheral Bus Master Interface
    output logic [31:0] bus_addr,
    output logic        bus_read_en,
    output logic        bus_write_en,
    output logic [31:0] bus_wdata,
    output logic [3:0]  bus_wstrb,
    input  logic [31:0] bus_rdata
);

    logic _unused_axi_meta;
    assign _unused_axi_meta = &{1'b0, s_aw.size, s_aw.burst, s_ar.size, s_ar.burst};

    typedef enum logic [2:0] {
        ST_IDLE     = 3'b000,
        ST_WR_DATA  = 3'b001,
        ST_WR_RESP  = 3'b010,
        ST_RD_PULSE = 3'b011,
        ST_RD_WAIT  = 3'b100,
        ST_RD_RESP  = 3'b101
    } state_t;

    state_t state;
    logic [AXI_ID_W-1:0]   id_q;
    logic [AXI_ADDR_W-1:0] addr_q;
    logic [7:0]            beats_rem_q;
    logic [31:0]           rdata_q;

    assign s_awready = (state == ST_IDLE);
    assign s_wready  = (state == ST_WR_DATA);
    assign s_bvalid  = (state == ST_WR_RESP);
    assign s_b.id    = id_q;
    assign s_b.resp  = AXI_RESP_OKAY;

    assign s_arready = (state == ST_IDLE) && !s_awvalid;
    assign s_rvalid  = (state == ST_RD_RESP);
    assign s_r.id    = id_q;
    assign s_r.data  = rdata_q;
    assign s_r.resp  = AXI_RESP_OKAY;
    assign s_r.last  = (beats_rem_q == 8'd0);

    assign bus_addr     = addr_q;
    assign bus_write_en = (state == ST_WR_DATA) && s_wvalid;
    assign bus_wdata    = s_w.data;
    assign bus_wstrb    = s_w.strb;
    assign bus_read_en  = (state == ST_RD_PULSE) || (state == ST_RD_WAIT);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state       <= ST_IDLE;
            id_q        <= '0;
            addr_q      <= 32'b0;
            beats_rem_q <= 8'd0;
            rdata_q     <= 32'b0;
        end else begin
            case (state)
                ST_IDLE: begin
                    if (s_awvalid) begin
                        id_q        <= s_aw.id;
                        addr_q      <= s_aw.addr;
                        beats_rem_q <= s_aw.len;
                        state       <= ST_WR_DATA;
                    end else if (s_arvalid) begin
                        id_q        <= s_ar.id;
                        addr_q      <= s_ar.addr;
                        beats_rem_q <= s_ar.len;
                        state       <= ST_RD_PULSE;
                    end
                end

                ST_WR_DATA: begin
                    if (s_wvalid) begin
                        addr_q <= addr_q + 32'd4;
                        if (s_w.last || (beats_rem_q == 8'd0)) begin
                            state <= ST_WR_RESP;
                        end else begin
                            beats_rem_q <= beats_rem_q - 8'd1;
                        end
                    end
                end

                ST_WR_RESP: begin
                    if (s_bready) begin
                        state <= ST_IDLE;
                    end
                end

                ST_RD_PULSE: begin
                    // Peripheral samples bus_read_en & bus_addr on this posedge
                    state <= ST_RD_WAIT;
                end

                ST_RD_WAIT: begin
                    // Peripheral bus_rdata is valid now; latch it for RVALID
                    rdata_q <= bus_rdata;
                    state   <= ST_RD_RESP;
                end

                ST_RD_RESP: begin
                    if (s_rready) begin
                        if (beats_rem_q == 8'd0) begin
                            state <= ST_IDLE;
                        end else begin
                            beats_rem_q <= beats_rem_q - 8'd1;
                            addr_q      <= addr_q + 32'd4;
                            state       <= ST_RD_PULSE;
                        end
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
