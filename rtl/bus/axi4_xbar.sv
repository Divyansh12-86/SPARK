// ============================================================================
// File:        axi4_xbar.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Multi-Master AXI4 Crossbar (3 Masters x 2 Slaves default).
//              Masters: M0 (CPU L1/PTW), M1 (PIM DMA), M2 (Spare/Stage B2)
//              Slaves:  S0 (Main Memory 0x8000_0000 - 0x8FFF_FFFF -> L2/DRAM)
//                       S1 (MMIO Peripheral Bridge -> BootROM/UART/CLINT/etc.)
//              Round-robin arbitration per slave, registered grants (no
//              combinational valid->ready loops).
// ============================================================================

module axi4_xbar
    import axi4_pkg::*;
#(
    parameter int NUM_MASTERS = 4,
    parameter int NUM_SLAVES  = 2
) (
    input  logic clk,
    input  logic rst_n,

    // Master Ports (from masters into xbar)
    input  logic     [NUM_MASTERS-1:0] m_awvalid,
    output logic     [NUM_MASTERS-1:0] m_awready,
    input  axi4_aw_t [NUM_MASTERS-1:0] m_aw,

    input  logic     [NUM_MASTERS-1:0] m_wvalid,
    output logic     [NUM_MASTERS-1:0] m_wready,
    input  axi4_w_t  [NUM_MASTERS-1:0] m_w,

    output logic     [NUM_MASTERS-1:0] m_bvalid,
    input  logic     [NUM_MASTERS-1:0] m_bready,
    output axi4_b_t  [NUM_MASTERS-1:0] m_b,

    input  logic     [NUM_MASTERS-1:0] m_arvalid,
    output logic     [NUM_MASTERS-1:0] m_arready,
    input  axi4_ar_t [NUM_MASTERS-1:0] m_ar,

    output logic     [NUM_MASTERS-1:0] m_rvalid,
    input  logic     [NUM_MASTERS-1:0] m_rready,
    output axi4_r_t  [NUM_MASTERS-1:0] m_r,

    // Slave Ports (from xbar out to slaves)
    output logic     [NUM_SLAVES-1:0]  s_awvalid,
    input  logic     [NUM_SLAVES-1:0]  s_awready,
    output axi4_aw_t [NUM_SLAVES-1:0]  s_aw,

    output logic     [NUM_SLAVES-1:0]  s_wvalid,
    input  logic     [NUM_SLAVES-1:0]  s_wready,
    output axi4_w_t  [NUM_SLAVES-1:0]  s_w,

    input  logic     [NUM_SLAVES-1:0]  s_bvalid,
    output logic     [NUM_SLAVES-1:0]  s_bready,
    input  axi4_b_t  [NUM_SLAVES-1:0]  s_b,

    output logic     [NUM_SLAVES-1:0]  s_arvalid,
    input  logic     [NUM_SLAVES-1:0]  s_arready,
    output axi4_ar_t [NUM_SLAVES-1:0]  s_ar,

    input  logic     [NUM_SLAVES-1:0]  s_rvalid,
    output logic     [NUM_SLAVES-1:0]  s_rready,
    input  axi4_r_t  [NUM_SLAVES-1:0]  s_r
);

    localparam int M_IDX_W = (NUM_MASTERS <= 1) ? 1 : $clog2(NUM_MASTERS);

    // Address Decode: S0 = Main RAM (0x8000_0000 - 0x8FFF_FFFF), S1 = MMIO
    function automatic logic decode_slave(input logic [31:0] addr);
        logic _unused_addr;
        _unused_addr = &{1'b0, addr[27:0]};
        return (addr[31:28] == 4'h8) ? 1'b0 : 1'b1;
    endfunction

    // ========================================================================
    // Write Channel State & Arbitration (per Slave)
    // ========================================================================
    logic [NUM_SLAVES-1:0]               wr_active;
    logic [NUM_SLAVES-1:0]               wr_aw_done;
    logic [NUM_SLAVES-1:0][M_IDX_W-1:0]  wr_grant;
    logic [NUM_SLAVES-1:0][M_IDX_W-1:0]  wr_rr_ptr;

    // ========================================================================
    // Read Channel State & Arbitration (per Slave)
    // ========================================================================
    logic [NUM_SLAVES-1:0]               rd_active;
    logic [NUM_SLAVES-1:0]               rd_ar_done;
    logic [NUM_SLAVES-1:0][M_IDX_W-1:0]  rd_grant;
    logic [NUM_SLAVES-1:0][M_IDX_W-1:0]  rd_rr_ptr;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            wr_active  <= '0;
            wr_aw_done <= '0;
            rd_active  <= '0;
            rd_ar_done <= '0;
            for (int s = 0; s < NUM_SLAVES; s++) begin
                wr_grant[s]  <= '0;
                wr_rr_ptr[s] <= '0;
                rd_grant[s]  <= '0;
                rd_rr_ptr[s] <= '0;
            end
        end else begin
            for (int s = 0; s < NUM_SLAVES; s++) begin
                // --- Write Arbitration ---
                if (!wr_active[s]) begin
                    for (int off = 0; off < NUM_MASTERS; off++) begin
                        int cand;
                        cand = (int'(wr_rr_ptr[s]) + off) % NUM_MASTERS;
                        if (m_awvalid[cand] && (decode_slave(m_aw[cand].addr) == s[0])) begin
                            wr_active[s]  <= 1'b1;
                            wr_aw_done[s] <= 1'b0;
                            wr_grant[s]   <= cand[M_IDX_W-1:0];
                            break;
                        end
                    end
                end else begin
                    if (s_awvalid[s] && s_awready[s]) begin
                        wr_aw_done[s] <= 1'b1;
                    end
                    if (s_bvalid[s] && s_bready[s]) begin
                        wr_active[s]  <= 1'b0;
                        wr_aw_done[s] <= 1'b0;
                        wr_rr_ptr[s]  <= M_IDX_W'((int'(wr_grant[s]) + 1) % NUM_MASTERS);
                    end
                end

                // --- Read Arbitration ---
                if (!rd_active[s]) begin
                    for (int off = 0; off < NUM_MASTERS; off++) begin
                        int cand;
                        cand = (int'(rd_rr_ptr[s]) + off) % NUM_MASTERS;
                        if (m_arvalid[cand] && (decode_slave(m_ar[cand].addr) == s[0])) begin
                            rd_active[s]  <= 1'b1;
                            rd_ar_done[s] <= 1'b0;
                            rd_grant[s]   <= cand[M_IDX_W-1:0];
                            break;
                        end
                    end
                end else begin
                    if (s_arvalid[s] && s_arready[s]) begin
                        rd_ar_done[s] <= 1'b1;
                    end
                    if (s_rvalid[s] && s_rready[s] && s_r[s].last) begin
                        rd_active[s]  <= 1'b0;
                        rd_ar_done[s] <= 1'b0;
                        rd_rr_ptr[s]  <= M_IDX_W'((int'(rd_grant[s]) + 1) % NUM_MASTERS);
                    end
                end
            end
        end
    end

    // Combinational Muxing (driven solely by registered grants)
    always_comb begin
        m_awready = '0;
        m_wready  = '0;
        m_bvalid  = '0;
        m_arready = '0;
        m_rvalid  = '0;
        for (int m = 0; m < NUM_MASTERS; m++) begin
            m_b[m] = '0;
            m_r[m] = '0;
        end

        for (int s = 0; s < NUM_SLAVES; s++) begin
            s_awvalid[s] = 1'b0;
            s_aw[s]      = '0;
            s_wvalid[s]  = 1'b0;
            s_w[s]       = '0;
            s_bready[s]  = 1'b0;
            s_arvalid[s] = 1'b0;
            s_ar[s]      = '0;
            s_rready[s]  = 1'b0;

            if (wr_active[s]) begin
                s_awvalid[s]            = !wr_aw_done[s] && m_awvalid[wr_grant[s]];
                s_aw[s]                 = m_aw[wr_grant[s]];
                m_awready[wr_grant[s]]  = !wr_aw_done[s] && s_awready[s];

                s_wvalid[s]             = m_wvalid[wr_grant[s]];
                s_w[s]                  = m_w[wr_grant[s]];
                m_wready[wr_grant[s]]   = s_wready[s];

                m_bvalid[wr_grant[s]]   = s_bvalid[s];
                m_b[wr_grant[s]]        = s_b[s];
                s_bready[s]             = m_bready[wr_grant[s]];
            end

            if (rd_active[s]) begin
                s_arvalid[s]            = !rd_ar_done[s] && m_arvalid[rd_grant[s]];
                s_ar[s]                 = m_ar[rd_grant[s]];
                m_arready[rd_grant[s]]  = !rd_ar_done[s] && s_arready[s];

                m_rvalid[rd_grant[s]]   = s_rvalid[s];
                m_r[rd_grant[s]]        = s_r[s];
                s_rready[s]             = m_rready[rd_grant[s]];
            end
        end
    end

endmodule
