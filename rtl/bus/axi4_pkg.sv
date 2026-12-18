// ============================================================================
// File:        axi4_pkg.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: AXI4 32-bit Bus Protocol Definitions (Stage B1).
//              Supports INCR bursts up to 8 beats (32-byte cache lines),
//              WSTRB sub-word writes, ARID/AWID, RLAST/WLAST, BRESP/RRESP.
// ============================================================================

package axi4_pkg;

    parameter int AXI_ADDR_W = 32;
    parameter int AXI_DATA_W = 32;
    parameter int AXI_STRB_W = 4;
    parameter int AXI_ID_W   = 4;

    // Burst types
    localparam logic [1:0] AXI_BURST_FIXED = 2'b00;
    localparam logic [1:0] AXI_BURST_INCR  = 2'b01;
    localparam logic [1:0] AXI_BURST_WRAP  = 2'b10;

    // Response codes
    localparam logic [1:0] AXI_RESP_OKAY   = 2'b00;
    localparam logic [1:0] AXI_RESP_EXOKAY = 2'b01;
    localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;
    localparam logic [1:0] AXI_RESP_DECERR = 2'b11;

    // Size encoding (4 bytes = 32-bit)
    localparam logic [2:0] AXI_SIZE_4B     = 3'b010;

    typedef struct packed {
        logic [AXI_ID_W-1:0]   id;
        logic [AXI_ADDR_W-1:0] addr;
        logic [7:0]            len;    // Beats - 1 (0..255; 7 = 8 beats)
        logic [2:0]            size;
        logic [1:0]            burst;
    } axi4_aw_t;

    typedef struct packed {
        logic [AXI_DATA_W-1:0] data;
        logic [AXI_STRB_W-1:0] strb;
        logic                  last;
    } axi4_w_t;

    typedef struct packed {
        logic [AXI_ID_W-1:0]   id;
        logic [1:0]            resp;
    } axi4_b_t;

    typedef struct packed {
        logic [AXI_ID_W-1:0]   id;
        logic [AXI_ADDR_W-1:0] addr;
        logic [7:0]            len;
        logic [2:0]            size;
        logic [1:0]            burst;
    } axi4_ar_t;

    typedef struct packed {
        logic [AXI_ID_W-1:0]   id;
        logic [AXI_DATA_W-1:0] data;
        logic [1:0]            resp;
        logic                  last;
    } axi4_r_t;

endpackage
