`timescale 1ns/1ps
module opennpu_dma #(
    parameter integer N_PORTS         = 6,
    parameter integer SUBBANKS        = 8,
    parameter integer MAX_BURST_BEATS = 128,
    parameter logic [32:0] DDR_LIMIT  = 33'h080000000,
    parameter integer ENABLE_DPB1     = 0
) (
    input  wire                   clk, rst_n,
    input  wire                   task_start,
    input  wire                   cmd_valid,
    output wire                   cmd_ready,
    input  wire [1:0]             cmd_group,
    input  wire [31:0]            cmd_src_byte, cmd_dst_byte, cmd_bytes,
    input  wire [15:0]            cmd_rows,
    input  wire [19:0]            cmd_ddr_pitch, cmd_sram_pitch,
    input  wire                   cmd_dpb1, cmd_hp0,
    input  wire [31:0]            cmd_wire_bytes, cmd_left_bytes,
    input  wire [15:0]            cmd_left_packets,
    input  wire                   cmd_dpb1_4way,
    input  wire [127:0]           cmd_q_bytes,
    input  wire [63:0]            cmd_q_packets,
    // v8 Pillar B: 4D Sliding-Window / Conv2D Zero-Pad / Coalesced Patch-Embedding DMA
    input  wire                   cmd_win_en,
    input  wire                   cmd_win_coalesce,
    input  wire                   cmd_win_pad_en,
    input  wire [15:0]            cmd_win_out_w,
    input  wire [19:0]            cmd_win_ox_ddr, cmd_win_ox_sram,
    input  wire [15:0]            cmd_win_out_h, cmd_win_in_h,
    input  wire [19:0]            cmd_win_oy_ddr, cmd_win_oy_sram,
    input  wire [7:0]             cmd_win_stride_h,
    input  wire [3:0]             cmd_win_pad_top,
    input  wire [31:0]            cmd_win_pad_cfg,
    input  wire [3:0]             dst_reserved,
    input  wire [7:0]             group_write_owner,
    input  wire [3:0]             lease_valid,
    output wire [3:0]             lease_ready,
    output wire [3:0]             group_lease_valid,
    input  wire [3:0]             group_lease_ready,
    output wire                   done_valid, done_error, fatal,
    input  wire                   done_ready,
    output reg  [1:0]             done_group,
    // 6-port AXI4 read master
    output wire [N_PORTS*32-1:0]  araddr,
    output wire [N_PORTS*8-1:0]   arlen,
    output wire [N_PORTS*3-1:0]   arsize, arprot,
    output wire [N_PORTS*2-1:0]   arburst,
    output wire [N_PORTS*4-1:0]   arid, arcache, arqos,
    output wire [N_PORTS-1:0]     arlock, arvalid,
    input  wire [N_PORTS-1:0]     arready,
    input  wire [N_PORTS*128-1:0] rdata,
    input  wire [N_PORTS*2-1:0]   rresp,
    input  wire [N_PORTS*4-1:0]   rid,
    input  wire [N_PORTS-1:0]     rlast, rvalid,
    output wire [N_PORTS-1:0]     rready,
    // 8-sub-bank x 4-group scratchpad write interface (32 valid/ready bits; shared 8x13b srow, 8x128b data)
    output wire [31:0]            dma_wr_valid,
    input  wire [31:0]            dma_wr_ready,
    output wire [8*13-1:0]        dma_wr_srow,
    output wire [1023:0]          dma_wr_data,
    output wire [127:0]           dma_wr_strb
);
    localparam [2:0] IDLE = 0, TRANSFER = 1, REJECT = 2,
                     WIN_CHK0 = 3, WIN_CHK1 = 4, WIN_CHK2 = 5, WIN_LAUNCH = 6;
    localparam [2:0] NW_IDLE = 0, NW_MUL = 1, NW_CMP = 2, NW_LAUNCH = 3, NW_REJECT = 4;

    reg [2:0] state;
    reg [2:0] nw_state;
    reg [2:0] active_cnt;
    reg       cur_allow_pipe;

    reg [31:0] w_src, w_dst, w_bytes, w_pad_cfg;
    reg [15:0] w_rows, w_out_w, w_out_h, w_in_h;
    reg [19:0] w_ddr_pitch, w_sram_pitch, w_ox_ddr, w_ox_sram, w_oy_ddr, w_oy_sram;
    reg [7:0]  w_stride_h;
    reg [3:0]  w_pad_top;
    reg        w_coalesce, w_pad_en;
    reg [40:0] w_sram_acc, w_ddr_acc;
    reg [15:0] w_iy_max;
    reg        w_pad_noddr;

    reg [31:0]  nw_src, nw_dst, nw_bytes, nw_ddr_bytes;
    reg [15:0]  nw_rows;
    reg [19:0]  nw_ddr_pitch, nw_sram_pitch;
    reg         nw_dpb1, nw_hp0;
    reg [31:0]  nw_wire_bytes, nw_left_bytes;
    reg [15:0]  nw_left_packets;
    reg         nw_dpb1_4way;
    reg [127:0] nw_q_bytes;
    reg [63:0]  nw_q_packets;
    reg [35:0]  nw_sram_span, nw_ddr_span;
    reg [40:0]  nw_sram_base, nw_ddr_base;

    wire [32:0] w_dst_limit = done_group[1] ? 33'd655360 : 33'd524288;
    wire compressed = (ENABLE_DPB1 != 0) && cmd_dpb1;
    wire [31:0] ddr_bytes = compressed ? cmd_wire_bytes : cmd_bytes;
    wire [15:0] eff_rows  = (cmd_rows == 16'd0) ? 16'd1 : cmd_rows;
    wire bad_pitch_align  = (eff_rows > 16'd1) && (|(cmd_ddr_pitch[3:0] | cmd_sram_pitch[3:0]));

    wire [7:0] win_eff_sw_in = (cmd_win_pad_cfg[19:12] == 8'd0) ? 8'd1 : cmd_win_pad_cfg[19:12];
    wire win_mode_bad = (cmd_win_coalesce && cmd_win_pad_en) ||
                        ((cmd_win_coalesce || cmd_win_pad_en) && (cmd_bytes[31:16] != 16'd0)) ||
                        (cmd_win_pad_en && (cmd_win_out_w > 16'd1) && (cmd_win_ox_ddr != {8'd0, win_eff_sw_in, 4'd0}));
    wire win_quick_bad = (cmd_bytes == 32'd0) || (cmd_rows == 16'd0) || (cmd_win_out_w == 16'd0) ||
                         (|(cmd_src_byte[3:0] | cmd_dst_byte[3:0] | cmd_bytes[3:0] |
                            cmd_ddr_pitch[3:0] | cmd_sram_pitch[3:0] |
                            cmd_win_ox_ddr[3:0] | cmd_win_ox_sram[3:0] |
                            cmd_win_oy_ddr[3:0] | cmd_win_oy_sram[3:0])) ||
                         win_mode_bad;
    wire nw_quick_bad  = (cmd_bytes == 32'd0) ||
                         (|(cmd_src_byte[3:0] | cmd_dst_byte[3:0] | cmd_bytes[3:0])) ||
                         bad_pitch_align ||
                         cmd_dpb1;
    wire quick_bad     = cmd_dpb1 || (cmd_win_en ? win_quick_bad : nw_quick_bad);

    wire [15:0] w_kh_m1     = w_rows - 16'd1;
    wire [15:0] w_ow_m1     = w_out_w - 16'd1;
    wire [15:0] w_oh_m1     = (w_out_h == 16'd0) ? 16'd0 : (w_out_h - 16'd1);
    wire [7:0]  w_eff_sh    = (w_stride_h == 8'd0) ? 8'd1 : w_stride_h;
    wire [15:0] w_in_hm1    = (w_in_h != 16'd0) ? (w_in_h - 16'd1) : 16'd0;
    wire [15:0] nw_eff_rows = (nw_rows == 16'd0) ? 16'd1 : nw_rows;
    wire [15:0] nw_rm1      = (nw_eff_rows > 16'd1) ? (nw_eff_rows - 16'd1) : 16'd0;

    wire [15:0] mul_a_op1 = (state == WIN_CHK0) ? w_oh_m1 :
                            (state == WIN_CHK1) ? w_kh_m1 :
                            (state == WIN_CHK2) ? w_ow_m1 : nw_rm1;
    wire [19:0] mul_a_op2 = (state == WIN_CHK0) ? w_oy_sram :
                            (state == WIN_CHK1) ? w_sram_pitch :
                            (state == WIN_CHK2) ? w_ox_sram : nw_sram_pitch;
    wire [35:0] mul_a_p   = mul_a_op1 * mul_a_op2;

    wire [15:0] mul_b_op1 = (state == WIN_CHK0) ? w_oh_m1 :
                            (state == WIN_CHK1) ? (w_pad_en ? w_iy_max : w_kh_m1) :
                            (state == WIN_CHK2) ? (w_coalesce ? w_out_w : w_ow_m1) : nw_rm1;
    wire [19:0] mul_b_op2 = (state == WIN_CHK0) ? (w_pad_en ? {12'd0, w_eff_sh} : w_oy_ddr) :
                            (state == WIN_CHK1) ? w_ddr_pitch :
                            (state == WIN_CHK2) ? (w_coalesce ? {4'd0, w_bytes[15:0]} : w_ox_ddr) : nw_ddr_pitch;
    wire [35:0] mul_b_p   = mul_b_op1 * mul_b_op2;

    wire [24:0] chk0_iy_reach  = mul_b_p[24:0] + {9'd0, w_kh_m1};
    wire        chk0_pad_noddr = (w_in_h == 16'd0) || (chk0_iy_reach < {21'd0, w_pad_top});
    wire [24:0] chk0_iy_cand   = chk0_pad_noddr ? 25'd0 : (chk0_iy_reach - {21'd0, w_pad_top});
    wire [15:0] chk0_iy_max    = (chk0_iy_cand < {9'd0, w_in_hm1}) ? chk0_iy_cand[15:0] : w_in_hm1;

    wire [40:0] chk2_sram_end  = w_sram_acc + {5'd0, mul_a_p};
    wire [40:0] chk2_ddr_end   = w_pad_en ? w_ddr_acc : (w_ddr_acc + {5'd0, mul_b_p});
    wire        chk2_oob       = (chk2_sram_end > {8'd0, w_dst_limit}) || (chk2_ddr_end > {8'd0, DDR_LIMIT});

    wire [40:0] nw_sram_end = nw_sram_base + {5'd0, nw_sram_span};
    wire [40:0] nw_ddr_end  = nw_ddr_base  + {5'd0, nw_ddr_span};
    wire        nw_oob      = (nw_sram_end > {8'd0, w_dst_limit}) || (nw_ddr_end > {8'd0, DDR_LIMIT});

    wire cmd_disjoint_rows = (eff_rows <= 16'd1) || ({12'd0, cmd_sram_pitch} >= cmd_bytes);
    wire cmd_fast_elig     = !cmd_win_en && !nw_quick_bad && !compressed && !cmd_hp0 && cmd_disjoint_rows;
    wire [2:0] total_inflight = active_cnt + ((nw_state != NW_IDLE) ? 3'd1 : 3'd0);
    wire can_pipe_accept   = (state == TRANSFER) && cur_allow_pipe && (nw_state == NW_IDLE) &&
                             cmd_fast_elig && (cmd_group == done_group) && (total_inflight < 3'd4);

    wire granted = dst_reserved[cmd_group] && (group_write_owner[cmd_group*2+:2] == 2'd2) && !lease_valid[cmd_group];
    wire raw_ready, raw_done, raw_error;
    wire [SUBBANKS-1:0]        raw_writes;
    wire [SUBBANKS-1:0]        raw_wr_ready;
    wire [SUBBANKS*13-1:0]     raw_wr_srow;
    wire [SUBBANKS*128-1:0]    raw_wr_data;
    wire lock_active = (state == TRANSFER) || (state == WIN_CHK0) || (state == WIN_CHK1) ||
                       (state == WIN_CHK2) || (state == WIN_LAUNCH);
    wire [3:0] lock_mask = lock_active ? (4'b1 << done_group) : 4'd0;
    assign group_lease_valid = lease_valid & ~lock_mask;
    assign lease_ready       = group_lease_ready & ~lock_mask;

    // -------------------------------------------------------------------------
    // CUT-B2a (8 sub-banks, 2-entry registered skids, reset-free 128-bit data!) + CUT-B2b
    // -------------------------------------------------------------------------
    reg          done_q_valid;
    reg          done_q_error;
    reg  [1:0]   wsk_cnt   [0:SUBBANKS-1];
    reg  [12:0]  wsk_srow0 [0:SUBBANKS-1], wsk_srow1 [0:SUBBANKS-1];
    reg  [127:0] wsk_dat0  [0:SUBBANKS-1], wsk_dat1  [0:SUBBANKS-1];

    wire [SUBBANKS-1:0] wsk_empty;
    for (genvar sb = 0; sb < SUBBANKS; sb = sb + 1) begin : g_wsk_e
        assign wsk_empty[sb] = (wsk_cnt[sb] == 2'd0);
    end
    wire                wr_skid_all_empty = &wsk_empty;
    wire [SUBBANKS-1:0] skid_wr_valid     = ~wsk_empty;
    wire [SUBBANKS-1:0] grp_wr_ready      = dma_wr_ready[8*done_group +: 8];

    wire raw_done_pending  = (state == TRANSFER) && (active_cnt != 3'd0) && raw_done && !done_q_valid;
    wire raw_done_draining = raw_done_pending && !wr_skid_all_empty;
    wire raw_done_ack      = raw_done_pending && wr_skid_all_empty;

    for (genvar sb = 0; sb < SUBBANKS; sb = sb + 1) begin : wr_skid
        assign raw_wr_ready[sb]           = rst_n && !raw_done_draining && (wsk_cnt[sb] < 2'd2);
        assign dma_wr_srow[13*sb +: 13]   = wsk_srow0[sb];
        assign dma_wr_data[128*sb +: 128] = wsk_dat0[sb];
        wire w_push = raw_writes[sb] && raw_wr_ready[sb];
        wire w_pop  = skid_wr_valid[sb] && lock_active && grp_wr_ready[sb];
        always @(posedge clk) begin
            if (!rst_n) begin
                wsk_cnt[sb] <= 2'd0;
            end else begin
                case ({w_push, w_pop})
                    2'b10: wsk_cnt[sb] <= wsk_cnt[sb] + 2'd1;
                    2'b01: wsk_cnt[sb] <= wsk_cnt[sb] - 2'd1;
                    default: ;
                endcase
            end
        end
        // Reset-free address & 128-bit payload flops (valid strictly gated by resettable wsk_cnt[sb])
        always @(posedge clk) begin
            case ({w_push, w_pop})
                2'b10: begin
                    if (wsk_cnt[sb] == 2'd0) begin
                        wsk_srow0[sb] <= raw_wr_srow[13*sb +: 13];
                        wsk_dat0[sb]  <= raw_wr_data[128*sb +: 128];
                    end else begin
                        wsk_srow1[sb] <= raw_wr_srow[13*sb +: 13];
                        wsk_dat1[sb]  <= raw_wr_data[128*sb +: 128];
                    end
                end
                2'b01: begin
                    wsk_srow0[sb] <= wsk_srow1[sb];
                    wsk_dat0[sb]  <= wsk_dat1[sb];
                end
                2'b11: begin
                    if (wsk_cnt[sb] == 2'd1) begin
                        wsk_srow0[sb] <= raw_wr_srow[13*sb +: 13];
                        wsk_dat0[sb]  <= raw_wr_data[128*sb +: 128];
                    end else begin
                        wsk_srow0[sb] <= wsk_srow1[sb];
                        wsk_dat0[sb]  <= wsk_dat1[sb];
                        wsk_srow1[sb] <= raw_wr_srow[13*sb +: 13];
                        wsk_dat1[sb]  <= raw_wr_data[128*sb +: 128];
                    end
                end
                default: ;
            endcase
        end
    end

    assign cmd_ready  = rst_n && !task_start && (
        ((state == IDLE) && (nw_state == NW_IDLE) && (quick_bad || granted)) ||
        (can_pipe_accept && granted)
    );

    wire nw_reject_valid = (state == TRANSFER) && (nw_state == NW_REJECT) && (active_cnt == 3'd0);
    assign done_valid  = rst_n && ((state == REJECT) || done_q_valid || nw_reject_valid);
    assign done_error  = (state == REJECT) || nw_reject_valid || (done_q_valid && done_q_error);
    assign dma_wr_strb = {128{1'b1}};
    for (genvar g = 0; g < 4; g++) begin : destination
        assign dma_wr_valid[8*g +: 8] = lock_mask[g] ? skid_wr_valid : 8'b0;
    end

    wire win_launch_active = (state == WIN_LAUNCH);
    wire nw_launch_active  = (state == TRANSFER) && (nw_state == NW_LAUNCH);
    wire start_raw         = win_launch_active || nw_launch_active;
    wire nw_launch_fire    = nw_launch_active && raw_ready;

    opennpu_burst_load #(
        .N_PORTS(N_PORTS), .SUBBANKS(SUBBANKS), .DEPTH(10240),
        .MAX_BURST_BEATS(MAX_BURST_BEATS), .DDR_LIMIT(DDR_LIMIT),
        .ENABLE_DPB1(ENABLE_DPB1), .ENABLE_HP0(1),
        .TRUST_WRAPPER_BOUNDS(ENABLE_DPB1 == 0)
    ) reader (
        .clk, .rst_n, .task_start, .start_valid(start_raw), .start_ready(raw_ready),
        .src_byte(win_launch_active ? w_src : nw_src),
        .dst_byte(win_launch_active ? w_dst : nw_dst),
        .byte_count(win_launch_active ? w_bytes : nw_bytes),
        .cmd_rows(win_launch_active ? w_rows : nw_rows),
        .ddr_pitch(win_launch_active ? w_ddr_pitch : nw_ddr_pitch),
        .sram_pitch(win_launch_active ? w_sram_pitch : nw_sram_pitch),
        .dpb1(win_launch_active ? 1'b0 : nw_dpb1),
        .single_port(win_launch_active ? 1'b0 : nw_hp0),
        .wire_bytes(nw_wire_bytes),
        .left_bytes(nw_left_bytes), .left_packets(nw_left_packets),
        .dpb1_4way(nw_dpb1_4way), .dpb1_q_bytes(nw_q_bytes), .dpb1_q_packets(nw_q_packets),
        .win_en(win_launch_active),
        .win_coalesce(w_coalesce), .win_pad_en(w_pad_en),
        .win_out_w(w_out_w), .win_ox_ddr(w_ox_ddr), .win_ox_sram(w_ox_sram),
        .win_out_h(w_out_h), .win_in_h(w_in_h),
        .win_oy_ddr(w_oy_ddr), .win_oy_sram(w_oy_sram),
        .win_stride_h(w_stride_h), .win_pad_top(w_pad_top), .win_pad_cfg(w_pad_cfg),
        .done_valid(raw_done), .done_ready(raw_done_ack),
        .done_error(raw_error), .fatal,
        .araddr, .arlen, .arsize, .arburst, .arid, .arlock, .arcache, .arprot, .arqos, .arvalid, .arready,
        .rdata, .rresp, .rid, .rlast, .rvalid, .rready,
        .wr_valid(raw_writes), .wr_ready(raw_wr_ready), .wr_addr(raw_wr_srow), .wr_data(raw_wr_data)
    );

    wire accept_fire   = cmd_valid && cmd_ready;
    wire done_fire     = done_valid && done_ready;
    wire raw_done_fire = done_q_valid && done_ready;

    always @(posedge clk) begin
        if (!rst_n) begin
            state           <= IDLE;
            nw_state        <= NW_IDLE;
            done_group      <= 2'd0;
            active_cnt      <= 3'd0;
            cur_allow_pipe  <= 1'b0;
            done_q_valid    <= 1'b0;
            done_q_error    <= 1'b0;
            w_src <= 32'd0; w_dst <= 32'd0; w_bytes <= 32'd0; w_pad_cfg <= 32'd0;
            w_rows <= 16'd0; w_out_w <= 16'd0; w_out_h <= 16'd0; w_in_h <= 16'd0;
            w_ddr_pitch <= 20'd0; w_sram_pitch <= 20'd0; w_ox_ddr <= 20'd0; w_ox_sram <= 20'd0;
            w_oy_ddr <= 20'd0; w_oy_sram <= 20'd0; w_stride_h <= 8'd0; w_pad_top <= 4'd0;
            w_coalesce <= 1'b0; w_pad_en <= 1'b0;
            w_sram_acc <= 41'd0; w_ddr_acc <= 41'd0; w_iy_max <= 16'd0; w_pad_noddr <= 1'b0;
            nw_src <= 32'd0; nw_dst <= 32'd0; nw_bytes <= 32'd0; nw_ddr_bytes <= 32'd0;
            nw_rows <= 16'd0; nw_ddr_pitch <= 20'd0; nw_sram_pitch <= 20'd0;
            nw_dpb1 <= 1'b0; nw_hp0 <= 1'b0;
            nw_wire_bytes <= 32'd0; nw_left_bytes <= 32'd0; nw_left_packets <= 16'd0;
            nw_dpb1_4way <= 1'b0; nw_q_bytes <= 128'd0; nw_q_packets <= 64'd0;
            nw_sram_span <= 36'd0; nw_ddr_span <= 36'd0;
            nw_sram_base <= 41'd0; nw_ddr_base <= 41'd0;
        end else case (state)
            IDLE: if (accept_fire) begin
                done_group <= cmd_group;
                if (quick_bad) begin
                    state          <= REJECT;
                    active_cnt     <= 3'd0;
                    cur_allow_pipe <= 1'b0;
                end else if (cmd_win_en) begin
                    state          <= WIN_CHK0;
                    active_cnt     <= 3'd0;
                    cur_allow_pipe <= 1'b0;
                    w_src          <= cmd_src_byte;
                    w_dst          <= cmd_dst_byte;
                    w_bytes        <= cmd_bytes;
                    w_rows         <= cmd_rows;
                    w_ddr_pitch    <= cmd_ddr_pitch;
                    w_sram_pitch   <= cmd_sram_pitch;
                    w_coalesce     <= cmd_win_coalesce;
                    w_pad_en       <= cmd_win_pad_en;
                    w_out_w        <= cmd_win_out_w;
                    w_ox_ddr       <= cmd_win_ox_ddr;
                    w_ox_sram      <= cmd_win_ox_sram;
                    w_out_h        <= cmd_win_out_h;
                    w_in_h         <= cmd_win_in_h;
                    w_oy_ddr       <= cmd_win_oy_ddr;
                    w_oy_sram      <= cmd_win_oy_sram;
                    w_stride_h     <= cmd_win_stride_h;
                    w_pad_top      <= cmd_win_pad_top;
                    w_pad_cfg      <= cmd_win_pad_cfg;
                    w_sram_acc     <= {9'd0, cmd_dst_byte} + {9'd0, cmd_bytes};
                    w_ddr_acc      <= {9'd0, cmd_src_byte} + ((cmd_win_coalesce || cmd_win_pad_en) ? 41'd0 : {9'd0, cmd_bytes});
                end else begin
                    state           <= TRANSFER;
                    nw_state        <= NW_MUL;
                    active_cnt      <= 3'd0;
                    cur_allow_pipe  <= cmd_fast_elig;
                    nw_src          <= cmd_src_byte;
                    nw_dst          <= cmd_dst_byte;
                    nw_bytes        <= cmd_bytes;
                    nw_ddr_bytes    <= ddr_bytes;
                    nw_rows         <= cmd_rows;
                    nw_ddr_pitch    <= cmd_ddr_pitch;
                    nw_sram_pitch   <= cmd_sram_pitch;
                    nw_dpb1         <= compressed;
                    nw_hp0          <= cmd_hp0;
                    nw_wire_bytes   <= cmd_wire_bytes;
                    nw_left_bytes   <= cmd_left_bytes;
                    nw_left_packets <= cmd_left_packets;
                    nw_dpb1_4way    <= cmd_dpb1_4way;
                    nw_q_bytes      <= cmd_q_bytes;
                    nw_q_packets    <= cmd_q_packets;
                end
            end
            WIN_CHK0: begin
                w_sram_acc <= w_sram_acc + {5'd0, mul_a_p};
                if (w_pad_en) begin
                    w_iy_max    <= chk0_iy_max;
                    w_pad_noddr <= chk0_pad_noddr;
                end else begin
                    w_ddr_acc <= w_ddr_acc + {5'd0, mul_b_p};
                end
                state <= WIN_CHK1;
            end
            WIN_CHK1: begin
                w_sram_acc <= w_sram_acc + {5'd0, mul_a_p};
                if (w_pad_en) begin
                    if (!w_pad_noddr)
                        w_ddr_acc <= w_ddr_acc + {5'd0, mul_b_p} + {25'd0, w_pad_cfg[11:0], 4'd0};
                end else begin
                    w_ddr_acc <= w_ddr_acc + {5'd0, mul_b_p};
                end
                state <= WIN_CHK2;
            end
            WIN_CHK2: begin
                if (chk2_oob) state <= REJECT;
                else          state <= WIN_LAUNCH;
            end
            WIN_LAUNCH: begin
                if (raw_ready) begin
                    state      <= TRANSFER;
                    active_cnt <= 3'd1;
                end
            end
            TRANSFER: begin
                if (raw_done_ack) begin
                    done_q_valid <= 1'b1;
                    done_q_error <= raw_error;
                end else if (raw_done_fire) begin
                    done_q_valid <= 1'b0;
                    done_q_error <= 1'b0;
                end
                case ({nw_launch_fire, raw_done_fire})
                    2'b10: active_cnt <= active_cnt + 3'd1;
                    2'b01: active_cnt <= active_cnt - 3'd1;
                    default: ;
                endcase

                case (nw_state)
                    NW_IDLE: if (accept_fire) begin
                        nw_state        <= NW_MUL;
                        nw_src          <= cmd_src_byte;
                        nw_dst          <= cmd_dst_byte;
                        nw_bytes        <= cmd_bytes;
                        nw_ddr_bytes    <= ddr_bytes;
                        nw_rows         <= cmd_rows;
                        nw_ddr_pitch    <= cmd_ddr_pitch;
                        nw_sram_pitch   <= cmd_sram_pitch;
                        nw_dpb1         <= compressed;
                        nw_hp0          <= cmd_hp0;
                        nw_wire_bytes   <= cmd_wire_bytes;
                        nw_left_bytes   <= cmd_left_bytes;
                        nw_left_packets <= cmd_left_packets;
                        nw_dpb1_4way    <= cmd_dpb1_4way;
                        nw_q_bytes      <= cmd_q_bytes;
                        nw_q_packets    <= cmd_q_packets;
                    end
                    NW_MUL: begin
                        nw_sram_span <= mul_a_p;
                        nw_ddr_span  <= mul_b_p;
                        nw_sram_base <= {9'd0, nw_dst} + {9'd0, nw_bytes};
                        nw_ddr_base  <= {9'd0, nw_src} + {9'd0, nw_ddr_bytes};
                        nw_state     <= NW_CMP;
                    end
                    NW_CMP: begin
                        nw_state <= nw_oob ? NW_REJECT : NW_LAUNCH;
                    end
                    NW_LAUNCH: if (raw_ready) begin
                        nw_state <= NW_IDLE;
                    end
                    NW_REJECT: if (nw_reject_valid && done_ready) begin
                        nw_state <= NW_IDLE;
                    end
                    default: nw_state <= NW_IDLE;
                endcase

                if ((nw_reject_valid && done_ready) ||
                    (raw_done_fire && (active_cnt == 3'd1) && !nw_launch_fire && (nw_state == NW_IDLE) && !accept_fire)) begin
                    state          <= IDLE;
                    cur_allow_pipe <= 1'b0;
                end
            end
            REJECT: if (done_fire) state <= IDLE;
            default: begin
                state    <= IDLE;
                nw_state <= NW_IDLE;
            end
        endcase
    end

`ifndef SYNTHESIS
    always @(posedge clk) if (rst_n) begin
        if (state == IDLE) begin
            assert (nw_state == NW_IDLE && active_cnt == 3'd0 && !done_q_valid && wr_skid_all_empty)
                else $fatal(1, "opennpu_dma IDLE invariant violated");
        end
        assert (!(done_q_valid && active_cnt == 3'd0))
            else $fatal(1, "opennpu_dma done_q_valid with active_cnt==0");
        assert (!(raw_done_ack && !wr_skid_all_empty))
            else $fatal(1, "opennpu_dma raw_done_ack before write skid drained");
        assert (!(nw_launch_fire && accept_fire))
            else $fatal(1, "opennpu_dma simultaneous launch & accept");
        assert (!(nw_reject_valid && done_q_valid))
            else $fatal(1, "opennpu_dma reject/done_q collision");
        if (task_start) begin
            assert ((state == IDLE) && (nw_state == NW_IDLE) && (active_cnt == 3'd0) &&
                    !done_q_valid && wr_skid_all_empty && !reader.busy)
                else $fatal(1, "opennpu_dma task_start while non-quiescent");
        end
    end
`endif
endmodule
