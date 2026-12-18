// ============================================================================
// File:        gpu_2d_top.sv
// Project:     SPARK — SystemVerilog Processor Architecture for RISC-V Kernel-boot
// Description: Asynchronous 2D Command-Queue GPU Blitter & Double-Buffered
//              Scanout Controller (MMIO 0x7000_0000, AXI4 Master M3).
//
//              Pixel Format: 16-bit/pixel (RGB444 in bits [11:0]), packed 2 px/word.
//              16-Byte Command Ring in DRAM:
//                Word 0: opcode (1=FILL_RECT, 2=DRAW_LINE, 3=BLIT_RECT, 4=SWAP_BUFFERS)
//                Word 1: FILL={y,x}, LINE={y0,x0}, BLIT=src_paddr
//                Word 2: FILL={h,w}, LINE={y1,x1}, BLIT={dst_y,dst_x}
//                Word 3: FILL=color, LINE=color,   BLIT={h,w}
// ============================================================================

module gpu_2d_top
    import axi4_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,

    // MMIO Slave Interface (0x7000_0000)
    input  logic        cs,
    input  logic        read_en,
    input  logic        write_en,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [15:0] addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0] write_data,
    output logic [31:0] read_data,

    // AXI4 Master Interface (M3 on axi4_xbar)
    output logic        m_awvalid,
    input  logic        m_awready,
    output axi4_aw_t    m_aw,
    output logic        m_wvalid,
    input  logic        m_wready,
    output axi4_w_t     m_w,
    input  logic        m_bvalid,
    output logic        m_bready,
    input  axi4_b_t     m_b,

    output logic        m_arvalid,
    input  logic        m_arready,
    output axi4_ar_t    m_ar,
    input  logic        m_rvalid,
    output logic        m_rready,
    input  axi4_r_t     m_r,

    // Display / Scanout / Coherence / Perf Hooks
    input  logic        vsync_in,
    output logic        doorbell_pulse,
    input  logic        coh_ready,
    output logic        gpu_done_irq,
    output logic [31:0] fb_front_base_out,
    output logic        gpu_active,
    output logic [31:0] gpu_cmd_cnt
);

    localparam logic [31:0] CMD_FILL_RECT    = 32'h01;
    localparam logic [31:0] CMD_DRAW_LINE    = 32'h02;
    localparam logic [31:0] CMD_BLIT_RECT    = 32'h03;
    localparam logic [31:0] CMD_SWAP_BUFFERS = 32'h04;

    // MMIO Registers
    logic [31:0] ring_base_q;
    logic [31:0] ring_size_q;
    logic [7:0]  tail_q;
    logic [7:0]  head_q;
    logic [31:0] fb_front_q;
    logic [31:0] fb_back_q;
    logic [31:0] fb_stride_q;
    logic        irq_pending_q;
    logic        vsync_flag_q;

    assign fb_front_base_out = fb_front_q;
    assign gpu_done_irq      = irq_pending_q;
    assign doorbell_pulse    = cs && write_en && (addr[7:0] == 8'h08);

    typedef enum logic [3:0] {
        ST_IDLE       = 4'd0,
        ST_COH_WAIT   = 4'd1,
        ST_CMD_AR     = 4'd2,
        ST_CMD_R      = 4'd3,
        ST_DECODE     = 4'd4,
        ST_FILL_ROW   = 4'd5,
        ST_FILL_AW    = 4'd6,
        ST_FILL_W     = 4'd7,
        ST_FILL_B     = 4'd8,
        ST_LINE_AW    = 4'd9,
        ST_LINE_W     = 4'd10,
        ST_LINE_B     = 4'd11,
        ST_BLIT_AR    = 4'd12,
        ST_BLIT_R     = 4'd13,
        ST_BLIT_AW    = 4'd14,
        ST_BLIT_W     = 4'd15
    } state_t;

    state_t state;
    logic   blit_wait_b_q;

    // Command Descriptor Registers
    logic [31:0] cmd_op_q, cmd_w1_q, cmd_w2_q, cmd_w3_q;
    logic [2:0]  beat_idx_q;
    logic [31:0] cmd_addr_q;

    // Rectangle / Blit Working Registers
    logic [15:0] cur_x_q, cur_y_q;
    logic [15:0] end_x_q, end_y_q;
    logic [15:0] rect_x0_q, rect_w_q;
    logic [15:0] color_q;
    logic [31:0] src_base_q;
    logic [31:0] src_row_addr_q;
    logic [31:0] wr_addr_q;
    logic [31:0] wr_data_q;
    logic [3:0]  wr_strb_q;
    logic [7:0]  burst_len_q;
    logic [3:0]  burst_rem_q;
    logic [31:0] blit_buf_q;

    // Bresenham Line Registers
    logic signed [16:0] lx_q, ly_q, lx1_q, ly1_q;
    logic signed [16:0] ldx_q, ldy_q, lerr_q;
    logic signed [16:0] lsx_q, lsy_q;

    wire busy = (state != ST_IDLE);
    assign gpu_active = busy;

    // Combinational MMIO Read (compatible with axi4_to_lite 2-cycle hold)
    always_comb begin
        read_data = 32'b0;
        if (cs && read_en) begin
            case (addr[7:0])
                8'h00: read_data = ring_base_q;
                8'h04: read_data = ring_size_q;
                8'h08: read_data = {24'b0, tail_q};
                8'h0C: read_data = {16'b0, head_q, 5'b0, vsync_flag_q, irq_pending_q, busy};
                8'h10: read_data = fb_front_q;
                8'h14: read_data = fb_back_q;
                8'h18: read_data = fb_stride_q;
                default: read_data = 32'b0;
            endcase
        end
    end

    // AXI4 Master Outputs
    assign m_awvalid = (state == ST_FILL_AW) || (state == ST_LINE_AW) || ((state == ST_BLIT_AW) && !blit_wait_b_q);
    assign m_aw.id   = 4'd3;
    assign m_aw.addr = wr_addr_q;
    assign m_aw.len  = (state == ST_FILL_AW) ? burst_len_q : 8'd0;
    assign m_aw.size = AXI_SIZE_4B;
    assign m_aw.burst= AXI_BURST_INCR;

    assign m_wvalid  = (state == ST_FILL_W) || (state == ST_LINE_W) || ((state == ST_BLIT_W) && !blit_wait_b_q);
    assign m_w.data  = (state == ST_FILL_W) ? {color_q, color_q} : wr_data_q;
    assign m_w.strb  = (state == ST_FILL_W) ? 4'hF : wr_strb_q;
    assign m_w.last  = (state == ST_FILL_W) ? (burst_rem_q == 4'd0) : 1'b1;
    assign m_bready  = (state == ST_FILL_B) || (state == ST_LINE_B) || blit_wait_b_q;

    assign m_arvalid = (state == ST_CMD_AR) || (state == ST_BLIT_AR);
    assign m_ar.id   = 4'd3;
    assign m_ar.addr = (state == ST_CMD_AR) ? cmd_addr_q : src_row_addr_q;
    assign m_ar.len  = (state == ST_CMD_AR) ? 8'd3 : 8'd0;
    assign m_ar.size = AXI_SIZE_4B;
    assign m_ar.burst= AXI_BURST_INCR;
    assign m_rready  = (state == ST_CMD_R) || (state == ST_BLIT_R);

    wire [7:0] next_head = (ring_size_q != 0 && ((int'(head_q) + 1) >= int'(ring_size_q))) ? 8'd0 : (head_q + 8'd1);

    // Helper: compute byte offset of pixel (x, y) in FB_BACK
    function automatic logic [31:0] px_word_addr(
        input logic [31:0] base,
        input logic [31:0] stride,
        input logic [15:0] x,
        input logic [15:0] y
    );
        logic [31:0] px_idx;
        px_idx = ({16'b0, y} * stride) + {16'b0, x};
        return base + {px_idx[30:1], 2'b00};
    endfunction

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state          <= ST_IDLE;
            blit_wait_b_q  <= 1'b0;
            ring_base_q    <= 32'b0;
            ring_size_q    <= 32'd16;
            tail_q         <= 8'd0;
            head_q         <= 8'd0;
            fb_front_q     <= 32'h8002_0000;
            fb_back_q      <= 32'h8004_6000;
            fb_stride_q    <= 32'd320;
            irq_pending_q  <= 1'b0;
            vsync_flag_q   <= 1'b0;
            cmd_op_q       <= 32'b0;
            cmd_w1_q       <= 32'b0;
            cmd_w2_q       <= 32'b0;
            cmd_w3_q       <= 32'b0;
            beat_idx_q     <= 3'd0;
            cmd_addr_q     <= 32'b0;
            cur_x_q        <= 16'd0;
            cur_y_q        <= 16'd0;
            end_x_q        <= 16'd0;
            end_y_q        <= 16'd0;
            rect_x0_q      <= 16'd0;
            rect_w_q       <= 16'd0;
            color_q        <= 16'd0;
            src_base_q     <= 32'b0;
            src_row_addr_q <= 32'b0;
            wr_addr_q      <= 32'b0;
            wr_data_q      <= 32'b0;
            wr_strb_q      <= 4'hF;
            burst_len_q    <= 8'd0;
            burst_rem_q    <= 4'd0;
            blit_buf_q     <= 32'b0;
            lx_q           <= '0;
            ly_q           <= '0;
            lx1_q          <= '0;
            ly1_q          <= '0;
            ldx_q          <= '0;
            ldy_q          <= '0;
            lerr_q         <= '0;
            lsx_q          <= '0;
            lsy_q          <= '0;
            gpu_cmd_cnt    <= 32'b0;
        end else begin
            if (vsync_in) vsync_flag_q <= 1'b1;

            // MMIO Register Writes
            if (cs && write_en) begin
                case (addr[7:0])
                    8'h00: ring_base_q <= write_data;
                    8'h04: ring_size_q <= (write_data != 0) ? write_data : 32'd16;
                    8'h08: tail_q      <= write_data[7:0];
                    8'h10: fb_front_q  <= write_data;
                    8'h14: fb_back_q   <= write_data;
                    8'h18: fb_stride_q <= (write_data != 0) ? write_data : 32'd320;
                    8'h1C: begin
                        irq_pending_q <= 1'b0;
                        vsync_flag_q  <= 1'b0;
                    end
                    default: ;
                endcase
            end

            case (state)
                ST_IDLE: begin
                    blit_wait_b_q <= 1'b0;
                    if (tail_q != head_q) begin
                        cmd_addr_q <= ring_base_q + {20'b0, head_q, 4'b0};
                        state      <= coh_ready ? ST_CMD_AR : ST_COH_WAIT;
                    end
                end

                ST_COH_WAIT: begin
                    if (coh_ready) state <= ST_CMD_AR;
                end

                ST_CMD_AR: begin
                    if (m_arready) begin
                        beat_idx_q <= 3'd0;
                        state      <= ST_CMD_R;
                    end
                end

                ST_CMD_R: begin
                    if (m_rvalid) begin
                        case (beat_idx_q[1:0])
                            2'd0: cmd_op_q <= m_r.data;
                            2'd1: cmd_w1_q <= m_r.data;
                            2'd2: cmd_w2_q <= m_r.data;
                            2'd3: cmd_w3_q <= m_r.data;
                        endcase
                        if (m_r.last || (beat_idx_q == 3'd3)) begin
                            state <= ST_DECODE;
                        end else begin
                            beat_idx_q <= beat_idx_q + 3'd1;
                        end
                    end
                end

                ST_DECODE: begin
                    case (cmd_op_q)
                        CMD_FILL_RECT: begin
                            rect_x0_q <= cmd_w1_q[15:0];
                            cur_x_q   <= cmd_w1_q[15:0];
                            cur_y_q   <= cmd_w1_q[31:16];
                            rect_w_q  <= cmd_w2_q[15:0];
                            end_x_q   <= cmd_w1_q[15:0] + cmd_w2_q[15:0];
                            end_y_q   <= cmd_w1_q[31:16] + cmd_w2_q[31:16];
                            color_q   <= cmd_w3_q[15:0];
                            if (cmd_w2_q[15:0] == 16'd0 || cmd_w2_q[31:16] == 16'd0) begin
                                head_q      <= next_head;
                                gpu_cmd_cnt <= gpu_cmd_cnt + 32'd1;
                                state       <= ST_IDLE;
                            end else begin
                                state <= ST_FILL_ROW;
                            end
                        end

                        CMD_DRAW_LINE: begin
                            logic signed [16:0] dx_abs, dy_abs;
                            lx_q    <= {1'b0, cmd_w1_q[15:0]};
                            ly_q    <= {1'b0, cmd_w1_q[31:16]};
                            lx1_q   <= {1'b0, cmd_w2_q[15:0]};
                            ly1_q   <= {1'b0, cmd_w2_q[31:16]};
                            dx_abs  = (cmd_w2_q[15:0] >= cmd_w1_q[15:0])
                                    ? signed'({1'b0, cmd_w2_q[15:0] - cmd_w1_q[15:0]})
                                    : signed'({1'b0, cmd_w1_q[15:0] - cmd_w2_q[15:0]});
                            dy_abs  = (cmd_w2_q[31:16] >= cmd_w1_q[31:16])
                                    ? signed'({1'b0, cmd_w2_q[31:16] - cmd_w1_q[31:16]})
                                    : signed'({1'b0, cmd_w1_q[31:16] - cmd_w2_q[31:16]});
                            ldx_q   <= dx_abs;
                            ldy_q   <= -dy_abs;
                            lsx_q   <= (cmd_w1_q[15:0] < cmd_w2_q[15:0]) ? 17'sd1 : -17'sd1;
                            lsy_q   <= (cmd_w1_q[31:16] < cmd_w2_q[31:16]) ? 17'sd1 : -17'sd1;
                            lerr_q  <= dx_abs - dy_abs;
                            color_q <= cmd_w3_q[15:0];
                            wr_addr_q <= px_word_addr(fb_back_q, fb_stride_q, cmd_w1_q[15:0], cmd_w1_q[31:16]);
                            wr_data_q <= {cmd_w3_q[15:0], cmd_w3_q[15:0]};
                            wr_strb_q <= cmd_w1_q[0] ? 4'b1100 : 4'b0011;
                            state     <= ST_LINE_AW;
                        end

                        CMD_BLIT_RECT: begin
                            src_base_q     <= cmd_w1_q;
                            src_row_addr_q <= cmd_w1_q;
                            rect_x0_q      <= cmd_w2_q[15:0];
                            cur_x_q        <= cmd_w2_q[15:0];
                            cur_y_q        <= cmd_w2_q[31:16];
                            rect_w_q       <= cmd_w3_q[15:0];
                            end_x_q        <= cmd_w2_q[15:0] + cmd_w3_q[15:0];
                            end_y_q        <= cmd_w2_q[31:16] + cmd_w3_q[31:16];
                            if (cmd_w3_q[15:0] == 16'd0 || cmd_w3_q[31:16] == 16'd0) begin
                                head_q      <= next_head;
                                gpu_cmd_cnt <= gpu_cmd_cnt + 32'd1;
                                state       <= ST_IDLE;
                            end else begin
                                state <= ST_BLIT_AR;
                            end
                        end

                        CMD_SWAP_BUFFERS: begin
                            fb_front_q    <= fb_back_q;
                            fb_back_q     <= fb_front_q;
                            irq_pending_q <= 1'b1;
                            head_q        <= next_head;
                            gpu_cmd_cnt   <= gpu_cmd_cnt + 32'd1;
                            state         <= ST_IDLE;
                        end

                        default: begin
                            head_q      <= next_head;
                            gpu_cmd_cnt <= gpu_cmd_cnt + 32'd1;
                            state       <= ST_IDLE;
                        end
                    endcase
                end

                // --- FILL_RECT (8-beat 32-bit bursts = 16 pixels/burst) ---
                ST_FILL_ROW: begin
                    logic [15:0] words_rem;
                    wr_addr_q <= px_word_addr(fb_back_q, fb_stride_q, cur_x_q, cur_y_q);
                    words_rem = (end_x_q - cur_x_q) >> 1;
                    if (words_rem >= 16'd8) begin
                        burst_len_q <= 8'd7;
                        burst_rem_q <= 4'd7;
                    end else if (words_rem > 16'd0) begin
                        burst_len_q <= 8'(words_rem - 16'd1);
                        burst_rem_q <= 4'(words_rem - 16'd1);
                    end else begin
                        burst_len_q <= 8'd0;
                        burst_rem_q <= 4'd0;
                    end
                    state <= ST_FILL_AW;
                end

                ST_FILL_AW: begin
                    if (m_awready) state <= ST_FILL_W;
                end

                ST_FILL_W: begin
                    if (m_wready) begin
                        if (burst_rem_q == 4'd0) begin
                            state <= ST_FILL_B;
                        end else begin
                            burst_rem_q <= burst_rem_q - 4'd1;
                        end
                    end
                end

                ST_FILL_B: begin
                    if (m_bvalid) begin
                        logic [15:0] px_done;
                        px_done = (16'(burst_len_q) + 16'd1) << 1;
                        if (cur_x_q + px_done >= end_x_q) begin
                            if (cur_y_q + 16'd1 >= end_y_q) begin
                                head_q      <= next_head;
                                gpu_cmd_cnt <= gpu_cmd_cnt + 32'd1;
                                state       <= ST_IDLE;
                            end else begin
                                cur_x_q <= rect_x0_q;
                                cur_y_q <= cur_y_q + 16'd1;
                                state   <= ST_FILL_ROW;
                            end
                        end else begin
                            cur_x_q <= cur_x_q + px_done;
                            state   <= ST_FILL_ROW;
                        end
                    end
                end

                // --- DRAW_LINE (Integer Bresenham) ---
                ST_LINE_AW: begin
                    if (m_awready) state <= ST_LINE_W;
                end

                ST_LINE_W: begin
                    if (m_wready) state <= ST_LINE_B;
                end

                ST_LINE_B: begin
                    if (m_bvalid) begin
                        if (lx_q == lx1_q && ly_q == ly1_q) begin
                            head_q      <= next_head;
                            gpu_cmd_cnt <= gpu_cmd_cnt + 32'd1;
                            state       <= ST_IDLE;
                        end else begin
                            logic signed [16:0] e2, nx, ny, nerr;
                            e2   = lerr_q <<< 1;
                            nx   = lx_q;
                            ny   = ly_q;
                            nerr = lerr_q;
                            if (e2 >= ldy_q) begin nerr = nerr + ldy_q; nx = nx + lsx_q; end
                            if (e2 <= ldx_q) begin nerr = nerr + ldx_q; ny = ny + lsy_q; end
                            lx_q      <= nx;
                            ly_q      <= ny;
                            lerr_q    <= nerr;
                            wr_addr_q <= px_word_addr(fb_back_q, fb_stride_q, nx[15:0], ny[15:0]);
                            wr_data_q <= {color_q, color_q};
                            wr_strb_q <= nx[0] ? 4'b1100 : 4'b0011;
                            state     <= ST_LINE_AW;
                        end
                    end
                end

                // --- BLIT_RECT (32-bit word copy = 2 pixels per beat) ---
                ST_BLIT_AR: begin
                    if (m_arready) state <= ST_BLIT_R;
                end

                ST_BLIT_R: begin
                    if (m_rvalid) begin
                        blit_buf_q    <= m_r.data;
                        wr_addr_q     <= px_word_addr(fb_back_q, fb_stride_q, cur_x_q, cur_y_q);
                        wr_data_q     <= m_r.data;
                        wr_strb_q     <= 4'hF;
                        blit_wait_b_q <= 1'b0;
                        state         <= ST_BLIT_AW;
                    end
                end

                ST_BLIT_AW: begin
                    if (!blit_wait_b_q) begin
                        if (m_awready) state <= ST_BLIT_W;
                    end
                end

                ST_BLIT_W: begin
                    if (!blit_wait_b_q) begin
                        if (m_wready) begin
                            blit_wait_b_q <= 1'b1;
                        end
                    end else if (m_bvalid) begin
                        blit_wait_b_q  <= 1'b0;
                        src_row_addr_q <= src_row_addr_q + 32'd4;
                        if (cur_x_q + 16'd2 >= end_x_q) begin
                            if (cur_y_q + 16'd1 >= end_y_q) begin
                                head_q      <= next_head;
                                gpu_cmd_cnt <= gpu_cmd_cnt + 32'd1;
                                state       <= ST_IDLE;
                            end else begin
                                cur_x_q <= rect_x0_q;
                                cur_y_q <= cur_y_q + 16'd1;
                                state   <= ST_BLIT_AR;
                            end
                        end else begin
                            cur_x_q <= cur_x_q + 16'd2;
                            state   <= ST_BLIT_AR;
                        end
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
