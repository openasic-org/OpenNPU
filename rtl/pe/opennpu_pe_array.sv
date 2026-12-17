`timescale 1ns/1ps
module opennpu_pe_array #(
    parameter integer ENABLE_M1_FOLD = 1
) (
    input  wire          clk,
    input  wire          rst_n,
    // Tile configuration & streaming K-control
    input  wire [1:0]    mode,             // 0: 16x16, 1: 4x64, 2: 4x16x4K, 3: 1x64x2K W4-g32 M=1 Fold
    input  wire          is_int8,          // 0: BFP/W4-g32 -> FP32 out, 1: WP486 2-MAC/DSP INT8 -> INT32 out
    input  wire          is_w4,            // 1: B input carries W4-g32 signed 4-bit weights + BF16 group scales
    input  wire          k_valid,
    input  wire          stripe_first,     // cycle 0 of each K-stripe (clears DSP PREG; in INT8: cycle 0 of tile)
    input  wire          stripe_last,      // final cycle of each K-stripe (captures DSP PREG -> amortized FP32 drain)
    input  wire          tile_first_stripe,// 1 during the very first K-stripe of a tile (clears FP32 acc_r)
    input  wire          tile_last_stripe, // 1 during the very last K-stripe of a tile (triggers MODE=2 reduce & done)
    // A inputs: 4 tile groups x 4 rows x 16-bit (BF16 or INT8 in [7:0]) + shared stripe exponents (4x4x8b)
    input  wire [255:0]  a_data,           // [t*64 + r*16 +: 16]
    input  wire [127:0]  a_exp,            // [t*32 + r*8  +: 8]
    // B inputs: 4 tile groups x 16 cols x 16-bit (BF16, or {w1_i8,w0_i8} in INT8, or {odd_s8,4'd0,w4} in W4) + exp/scale
    input  wire [1023:0] b_data,           // [t*256 + c*16 +: 16]
    input  wire [511:0]  b_exp,            // [t*128 + c*8  +: 8] (used when !is_w4)
    input  wire [1023:0] b_w4_scale,       // [t*256 + c*16 +: 16] BF16 group scale per col when is_w4==1
    // Streaming tile result readout interface (16 cols x 32b = 512b per cycle)
    output reg           result_valid,
    output reg  [1:0]    result_tile,      // 0..3 (MODE=0: row group, MODE=1/3: col group, MODE=2: 0 only)
    output reg  [1:0]    result_row,       // 0..3 within tile (always 0 in MODE=3)
    output reg           result_hi_half,   // 0: FP32 or INT8 col_even, 1: INT8 WP486 col_odd
    output reg  [511:0]  result_row_data,  // 16 x 32-bit (FP32 in BFP/W4 mode, signed INT32 in INT8 mode)
    output reg           nan_inf_flag
);
    // r5 input boundary: the complete command and payload share one edge.
    // Only controls reset. Invalid payload is never issued to the array.
    (* keep = "true", max_fanout = 48 *) reg [1:0] pin_mode;
    (* keep = "true", max_fanout = 48 *) reg pin_is_int8;
    (* keep = "true", max_fanout = 48 *) reg pin_is_w4;
    (* keep = "true", max_fanout = 48 *) reg pin_k_valid;
    (* keep = "true", max_fanout = 48 *) reg pin_stripe_first;
    (* keep = "true", max_fanout = 48 *) reg pin_stripe_last;
    (* keep = "true", max_fanout = 48 *) reg pin_tile_first_stripe;
    (* keep = "true", max_fanout = 48 *) reg pin_tile_last_stripe;
    (* dont_touch = "true" *) reg [255:0] pin_a_data;
    (* dont_touch = "true" *) reg [127:0] pin_a_exp;
    (* dont_touch = "true" *) reg [1023:0] pin_b_data;
    (* dont_touch = "true" *) reg [511:0] pin_b_exp;
    (* dont_touch = "true" *) reg [1023:0] pin_b_w4_scale;
    always @(posedge clk) begin
        if (!rst_n) begin
            pin_mode <= 0;
            pin_is_int8 <= 0;
            pin_is_w4 <= 0;
            pin_k_valid <= 0;
            pin_stripe_first <= 0;
            pin_stripe_last <= 0;
            pin_tile_first_stripe <= 0;
            pin_tile_last_stripe <= 0;
        end else begin
            pin_mode <= mode;
            pin_is_int8 <= is_int8;
            pin_is_w4 <= is_w4;
            pin_k_valid <= k_valid;
            pin_stripe_first <= stripe_first;
            pin_stripe_last <= stripe_last;
            pin_tile_first_stripe <= tile_first_stripe;
            pin_tile_last_stripe <= tile_last_stripe;
        end
        pin_a_data <= a_data;
        pin_a_exp <= a_exp;
        pin_b_data <= b_data;
        pin_b_exp <= b_exp;
        pin_b_w4_scale <= b_w4_scale;
    end

    // -------------------------------------------------------------------------
    // 1. Stage-0 Boundary Aligners/W4 Dequantizers + Stage-1 Per-Tile-Per-Quad Fanout Regs
    // -------------------------------------------------------------------------
    reg [1:0] mode_r0, mode_r1;
    reg       is_int8_r0, is_int8_r1;
    reg       is_w4_r0;
    reg       k_valid_r0, k_valid_r1, sfirst_r0, sfirst_r1, slast_r0, slast_r1;
    reg       tfirst_r0, tfirst_r1, tlast_r0, tlast_r1;

    wire signed [15:0] a_al  [0:3][0:3];
    wire signed [15:0] b_al  [0:3][0:15];
    wire signed [7:0]  b1_al [0:3][0:15];
    wire [15:0]        a_nan_vec;
    wire [63:0]        b_nan_vec;
    reg  [7:0]         a_exp_r0 [0:3][0:3];
    reg  [7:0]         b_exp_r0 [0:3][0:15];

    // Read at T_last+7..T_last+10 (4-cycle scan), strictly >=7 cycles before next pin_stripe_last (>=T_last+17)!
    reg [7:0] fold_sc_pend [0:3][0:15];

    always @(posedge clk) begin
        if (!rst_n) begin
            mode_r0 <= 2'd0; mode_r1 <= 2'd0;
            is_int8_r0 <= 1'b0; is_int8_r1 <= 1'b0;
            is_w4_r0 <= 1'b0;
            k_valid_r0 <= 1'b0; k_valid_r1 <= 1'b0;
            sfirst_r0  <= 1'b0; sfirst_r1  <= 1'b0;
            slast_r0   <= 1'b0; slast_r1   <= 1'b0;
            tfirst_r0  <= 1'b0; tfirst_r1  <= 1'b0;
            tlast_r0   <= 1'b0; tlast_r1   <= 1'b0;
            for (integer t = 0; t < 4; t = t + 1)
                for (integer c = 0; c < 16; c = c + 1)
                    fold_sc_pend[t][c] <= 8'd0;
        end else begin
            mode_r0    <= pin_mode;        mode_r1    <= mode_r0;
            is_int8_r0 <= pin_is_int8;     is_int8_r1 <= is_int8_r0;
            is_w4_r0   <= pin_is_w4;
            k_valid_r0 <= pin_k_valid;     k_valid_r1 <= k_valid_r0;
            sfirst_r0  <= pin_stripe_first; sfirst_r1 <= sfirst_r0;
            slast_r0   <= pin_stripe_last;  slast_r1  <= slast_r0;
            tfirst_r0  <= pin_tile_first_stripe; tfirst_r1 <= tfirst_r0;
            tlast_r0   <= pin_tile_last_stripe;  tlast_r1  <= tlast_r0;
            if ((ENABLE_M1_FOLD != 0) && pin_k_valid && pin_stripe_last && (pin_mode == 2'd3)) begin
                for (integer t = 0; t < 4; t = t + 1)
                    for (integer c = 0; c < 16; c = c + 1)
                        fold_sc_pend[t][c] <= {pin_b_w4_scale[t*256 + c*16 + 15],
                                               pin_b_w4_scale[t*256 + c*16 +: 7]};
            end
        end
    end

    for (genvar t = 0; t < 4; t = t + 1) begin : align_tile
        for (genvar r = 0; r < 4; r = r + 1) begin : a_row
            opennpu_bfp_group_aligner #(.ENABLE_M1_FOLD(0)) u_al_a (
                .clk, .rst_n, .is_int8(pin_is_int8), .is_w4(1'b0),
                .in_raw16(pin_a_data[t*64 + r*16+:16]), .w4_scale_bf16(16'd0), .exp_blk(pin_a_exp[t*32 + r*8+:8]),
                .out_s16(a_al[t][r]), .out_b1_s8(), .nan_inf_seen(a_nan_vec[t*4 + r])
            );
            always @(posedge clk) begin
                if (!rst_n) a_exp_r0[t][r] <= 8'd0;
                else        a_exp_r0[t][r] <= (pin_mode[0]) ? pin_a_exp[r*8+:8] : pin_a_exp[t*32 + r*8+:8];
            end
        end

        for (genvar c = 0; c < 16; c = c + 1) begin : b_col
            wire [15:0] b_raw_t   = pin_b_data[t*256 + c*16+:16];
            wire [15:0] b_sc_t    = pin_b_w4_scale[t*256 + c*16+:16];
            wire [7:0]  b_exp_t   = pin_b_exp[t*128 + c*8+:8];
            wire [7:0]  b_mux_exp = (pin_mode == 2'd0) ? pin_b_exp[c*8+:8] : b_exp_t;
            wire [15:0] b_mux_sc  = (pin_mode == 2'd0) ? pin_b_w4_scale[c*16+:16] : b_sc_t;
            // H1: Preserve exact un-clamped BF16 scale exponent; +3 W4 offset is added in 10-bit sel_esum!
            wire [7:0]  b_eff_exp = pin_is_w4 ? b_mux_sc[14:7] : b_mux_exp;
            opennpu_bfp_group_aligner #(.ENABLE_M1_FOLD(ENABLE_M1_FOLD)) u_al_b (
                .clk, .rst_n, .is_int8(pin_is_int8), .is_w4(pin_is_w4),
                .in_raw16(b_raw_t), .w4_scale_bf16(b_sc_t), .exp_blk(b_exp_t),
                .out_s16(b_al[t][c]), .out_b1_s8(b1_al[t][c]), .nan_inf_seen(b_nan_vec[t*16 + c])
            );
            always @(posedge clk) begin
                if (!rst_n) b_exp_r0[t][c] <= 8'd0;
                else        b_exp_r0[t][c] <= b_eff_exp;
            end
        end
    end

    // -------------------------------------------------------------------------
    // 2. Four 4x16 DSP48E2 Compute Tiles (EXACTLY 256 DSP48E2) + 16 4x4 FP32 Accs
    // -------------------------------------------------------------------------
    // Aligned to DSP Stage-4 capture: 1 stage (_r1) + 5 stages (v_p[0..3] -> bfp_hold_valid) = 6 stages from _r0!
    reg [5:0]  tfirst_p, tlast_p, is_w4_p;
    reg [1:0]  mode_p  [0:5];
    reg [7:0]  a_exp_d [0:5][0:3][0:3];
    reg [7:0]  b_exp_d [0:5][0:3][0:15];

    always @(posedge clk) begin
        if (!rst_n) begin
            tfirst_p <= 6'd0; tlast_p <= 6'd0; is_w4_p <= 6'd0;
            for (integer s = 0; s < 6; s = s + 1) begin
                mode_p[s] <= 2'd0;
                for (integer t = 0; t < 4; t = t + 1) begin
                    for (integer r = 0; r < 4; r = r + 1) a_exp_d[s][t][r] <= 8'd0;
                    for (integer c = 0; c < 16; c = c + 1) b_exp_d[s][t][c] <= 8'd0;
                end
            end
        end else begin
            tfirst_p  <= {tfirst_p[4:0], tfirst_r0};
            tlast_p   <= {tlast_p[4:0],  tlast_r0};
            is_w4_p   <= {is_w4_p[4:0],  is_w4_r0};
            mode_p[0] <= mode_r0;
            for (integer s = 1; s < 6; s = s + 1) mode_p[s] <= mode_p[s-1];
            for (integer t = 0; t < 4; t = t + 1) begin
                for (integer r = 0; r < 4; r = r + 1) begin
                    a_exp_d[0][t][r] <= a_exp_r0[t][r];
                    for (integer s = 1; s < 6; s = s + 1) a_exp_d[s][t][r] <= a_exp_d[s-1][t][r];
                end
                for (integer c = 0; c < 16; c = c + 1) begin
                    b_exp_d[0][t][c] <= b_exp_r0[t][c];
                    for (integer s = 1; s < 6; s = s + 1) b_exp_d[s][t][c] <= b_exp_d[s-1][t][c];
                end
            end
        end
    end

    wire               pe_bfp_v    [0:3][0:3][0:15];
    wire signed [37:0] pe_bfp_s    [0:3][0:3][0:15];
    wire [2:0]         pe_bfp_hi3  [0:3][0:15];      // r=1 only (p_r3[40:38])
    wire               pe_fold_ov  [0:3][0:3];       // r=2, c%4==0 (16 slices total)
    wire               pe_i8_v     [0:3][0:3][0:15];
    wire signed [31:0] pe_i8_a0    [0:3][0:3][0:15];
    wire signed [31:0] pe_i8_a1    [0:3][0:3][0:15];

    wire [31:0] tile_fp32_rd  [0:3][0:15];
    wire        col_acc_ov    [0:3][0:3];
    wire [3:0]  col_acc_oidx  [0:3][0:3];
    wire        col_acc_otlast[0:3][0:3];
    wire [15:0] col_acc_nan_inf;

    // (0..3 = launch 4 fold ops into u_pe[t][2][cg*4], 4..5 = DSP pipe wait, 6..9 = capture into u_acc row 0!)
    reg        scan_active;
    reg [3:0]  scan_idx;
    reg        scan_tfirst;
    reg        scan_tlast;
    reg        scan_is_w4;
    reg        scan_is_fold;
    reg [7:0]  scan_aexp [0:3][0:3];
    reg [7:0]  scan_bexp [0:3][0:15];

    wire bfp_cap_pulse = pe_bfp_v[0][0][0];
    wire i8_cap_pulse  = pe_i8_v[0][0][0];

    wire       cur_scan_valid  = bfp_cap_pulse || scan_active;
    wire [3:0] cur_scan_idx    = bfp_cap_pulse ? 4'd0        : scan_idx;
    wire       cur_scan_tfirst = bfp_cap_pulse ? tfirst_p[5] : scan_tfirst;
    wire       cur_scan_tlast  = bfp_cap_pulse ? tlast_p[5]  : scan_tlast;
    wire       cur_scan_w4     = bfp_cap_pulse ? is_w4_p[5]  : scan_is_w4;
    wire       cur_scan_fold   = (ENABLE_M1_FOLD != 0) &&
                                 (bfp_cap_pulse ? (mode_p[5] == 2'd3) : scan_is_fold);

    // Single unified 4-bit grp_s_idx = fold_acc_v ? 4'd8 : cur_scan_idx keeps ALL 16x38 sel_r0..r3/sel_sum
    // 16:1 trees on the exact same LUT6+MUXF7+MUXF8 packing as FOLD=0 (zero broken MUXF7/MUXF8!).
    wire       fold_launch_v   = (ENABLE_M1_FOLD != 0) && cur_scan_valid && cur_scan_fold && (cur_scan_idx[3:2] == 2'd0);
    wire       fold_acc_v      = (ENABLE_M1_FOLD != 0) && cur_scan_valid && cur_scan_fold && (cur_scan_idx >= 4'd6);
    wire [1:0] fold_acc_csub   = {~cur_scan_idx[1], cur_scan_idx[0]}; // (idx - 6)[1:0] for idx in 6..9
    wire [3:0] grp_s_idx       = fold_acc_v ? 4'd8 : cur_scan_idx;    // row=2, csub=0 during fold_acc_v
    wire [1:0] grp_be_csub     = fold_acc_v ? fold_acc_csub : cur_scan_idx[1:0];
    wire [1:0] grp_exp_row     = fold_acc_v ? 2'd0          : cur_scan_idx[3:2];
    wire [3:0] grp_acc_idx     = fold_acc_v ? {2'd0, fold_acc_csub} : cur_scan_idx;
    wire       grp_acc_iv      = fold_acc_v || (cur_scan_valid && !cur_scan_fold);

    always @(posedge clk) begin
        if (!rst_n) begin
            scan_active <= 1'b0; scan_idx <= 4'd0; scan_tfirst <= 1'b0; scan_tlast <= 1'b0;
            scan_is_w4 <= 1'b0; scan_is_fold <= 1'b0;
            for (integer t = 0; t < 4; t = t + 1) begin
                for (integer r = 0; r < 4; r = r + 1) scan_aexp[t][r] <= 8'd0;
                for (integer c = 0; c < 16; c = c + 1) scan_bexp[t][c] <= 8'd0;
            end
        end else begin
            if (bfp_cap_pulse) begin
                scan_active  <= 1'b1;
                scan_idx     <= 4'd1;
                scan_tfirst  <= tfirst_p[5];
                scan_tlast   <= tlast_p[5];
                scan_is_w4   <= is_w4_p[5];
                scan_is_fold <= (ENABLE_M1_FOLD != 0) && (mode_p[5] == 2'd3);
                for (integer t = 0; t < 4; t = t + 1) begin
                    for (integer r = 0; r < 4; r = r + 1) scan_aexp[t][r] <= a_exp_d[5][t][r];
                    for (integer c = 0; c < 16; c = c + 1) scan_bexp[t][c] <= b_exp_d[5][t][c];
                end
            end else if (scan_active) begin
                if (scan_idx == (scan_is_fold ? 4'd9 : 4'd15))
                    scan_active <= 1'b0;
                else
                    scan_idx    <= scan_idx + 4'd1;
            end
        end
    end

    wire [1:0] acc_rd_row;

    for (genvar t = 0; t < 4; t = t + 1) begin : tile
        (* dont_touch = "true" *) reg [1:0] mode_q_r0 [0:3];
        (* dont_touch = "true" *) reg       is_int8_q_r1 [0:3];
        reg       fold_q_r1 [0:3];
        (* dont_touch = "true" *) reg       k_valid_q_r1 [0:3];
        (* dont_touch = "true" *) reg       sfirst_q_r1  [0:3];
        (* dont_touch = "true" *) reg       slast_q_r1   [0:3];
        (* dont_touch = "true" *) reg signed [15:0] a_tile_q_r [0:3][0:3]; // [quad 0..3][row 0..3]
        reg signed [15:0] b0_tile_r    [0:15];
        reg signed [7:0]  b1_tile_r    [0:15];
        reg signed [7:0]  b1_r1_tile_r [0:15]; // r=1 only, shares b1_mux wire + FF SR clear -> 0 datapath LUTs!

        // Per-quad local S0 pipeline regs feeding u_pe[t][2][q*4] (zero tile-level 4:1 muxes!)
        wire [6:0]         f_in_mant [0:3];
        wire               f_in_neg  [0:3];
        wire               f_in_zero [0:3];
        wire signed [22:0] f_in_raw1 [0:3];
        wire signed [33:0] f_in_even [0:3];

        reg                f_s0_v    [0:3];
        reg signed [22:0]  f_s0_raw1 [0:3];
        reg signed [33:0]  f_s0_even [0:3];

        for (genvar q = 0; q < 4; q = q + 1) begin : quad_rep
            // Signed 9-bit BF16 scale mantissa (-255..-128 or +128..+255) -> eliminates DSP pre/post-adder negate!
            wire signed [8:0] f_sm_pos    = $signed({2'b01, f_in_mant[q]});
            wire signed [8:0] f_sm_signed = f_in_neg[q] ? (-f_sm_pos) : f_sm_pos;
            always @(posedge clk) begin
                if (!rst_n) begin
                    mode_q_r0[q]    <= 2'd0;
                    is_int8_q_r1[q] <= 1'b0;
                    fold_q_r1[q]    <= 1'b0;
                    k_valid_q_r1[q] <= 1'b0;
                    sfirst_q_r1[q]  <= 1'b0;
                    slast_q_r1[q]   <= 1'b0;
                    for (integer r = 0; r < 4; r = r + 1)
                        if (r != 2) a_tile_q_r[q][r] <= 16'sd0;
                end else begin
                    mode_q_r0[q]    <= pin_mode;
                    is_int8_q_r1[q] <= is_int8_r0;
                    fold_q_r1[q]    <= (ENABLE_M1_FOLD != 0) && (mode_q_r0[q] == 2'd3);
                    k_valid_q_r1[q] <= k_valid_r0;
                    sfirst_q_r1[q]  <= sfirst_r0;
                    slast_q_r1[q]   <= slast_r0;
                    for (integer r = 0; r < 4; r = r + 1) begin
                        if (r != 2) begin
                            a_tile_q_r[q][r] <= (t > 0 && mode_q_r0[q][0]) ? a_al[0][r] : a_al[t][r];
                        end
                    end
                end
                // Row 2: [3:0] uses FF synchronous reset (SR) when fold_launch_v -> 0 extra LUTs on 64 bits!
                if (!rst_n || ((ENABLE_M1_FOLD != 0) && fold_launch_v))
                    a_tile_q_r[q][2][3:0] <= 4'd0;
                else
                    a_tile_q_r[q][2][3:0] <= (t > 0 && mode_q_r0[q][0]) ? a_al[0][2][3:0] : a_al[t][2][3:0];

                if (!rst_n)
                    a_tile_q_r[q][2][15:4] <= 12'd0;
                else if ((ENABLE_M1_FOLD != 0) && fold_launch_v)
                    a_tile_q_r[q][2][15:4] <= $signed({{3{f_sm_signed[8]}}, f_sm_signed});
                else
                    a_tile_q_r[q][2][15:4] <= (t > 0 && mode_q_r0[q][0]) ? a_al[0][2][15:4] : a_al[t][2][15:4];
            end
        end

        wire signed [7:0] b1_mux [0:15];
        for (genvar c = 0; c < 16; c = c + 1) begin : g_b1_mux
            assign b1_mux[c] = (t > 0 && mode_q_r0[c >> 2] == 2'd0) ? b1_al[0][c] : b1_al[t][c];
        end

        always @(posedge clk) begin
            for (integer c = 0; c < 16; c = c + 1) begin
                if (!rst_n)
                    b0_tile_r[c] <= 16'sd0;
                else
                    b0_tile_r[c] <= (t > 0 && mode_q_r0[c >> 2] == 2'd0) ? b_al[0][c] : b_al[t][c];

                // Uses FF synchronous reset (SR) pin when !is_int8_r0 -> 0 extra LUTs on r=0,2,3!
                if (!rst_n || ((ENABLE_M1_FOLD != 0) && !is_int8_r0))
                    b1_tile_r[c] <= 8'sd0;
                else
                    b1_tile_r[c] <= b1_mux[c];

                if (ENABLE_M1_FOLD != 0) begin
                    // SR-cleared unless INT8 or mode==3 -> makes pe_b_data[15:8] don't-care in legacy W4 mode==1!
                    if (!rst_n || (!is_int8_r0 && (mode_q_r0[c >> 2] != 2'd3)))
                        b1_r1_tile_r[c] <= 8'sd0;
                    else
                        b1_r1_tile_r[c] <= b1_mux[c];
                end else begin
                    b1_r1_tile_r[c] <= 8'sd0;
                end
            end
        end

        for (genvar r = 0; r < 4; r = r + 1) begin : row
            for (genvar c = 0; c < 16; c = c + 1) begin : col
                localparam integer SLICE_ROLE = (ENABLE_M1_FOLD == 0) ? 0 :
                                                (r == 1) ? 1 :
                                                ((r == 2) && ((c % 4) == 0)) ? 2 : 0;
                wire [2:0] dummy_hi3;
                wire       dummy_fov;
                opennpu_pe_dsp_slice #(
                    .FOLD_ROLE(SLICE_ROLE),
                    .ENABLE_M1_FOLD(ENABLE_M1_FOLD)
                ) u_pe (
                    .clk, .rst_n,
                    .is_int8(is_int8_q_r1[c >> 2]),
                    .k_valid(k_valid_q_r1[c >> 2]),
                    .k_first(sfirst_q_r1[c >> 2]),
                    .k_last(slast_q_r1[c >> 2]),
                    .a_s16(a_tile_q_r[c >> 2][r]),
                    .b0_s16(b0_tile_r[c]),
                    .b1_s8(((ENABLE_M1_FOLD != 0) && (r == 1)) ? b1_r1_tile_r[c] : b1_tile_r[c]),
                    .fold_en((SLICE_ROLE != 0) ? fold_q_r1[c >> 2] : 1'b0),
                    .fold_mul_v((SLICE_ROLE == 2) ? f_s0_v[c >> 2] : 1'b0),
                    .fold_raw1_s23((SLICE_ROLE == 2) ? f_s0_raw1[c >> 2] : 23'sd0),
                    .fold_even_s34((SLICE_ROLE == 2) ? f_s0_even[c >> 2] : 34'sd0),
                    .bfp_hold_valid(pe_bfp_v[t][r][c]),
                    .bfp_hold_sum(pe_bfp_s[t][r][c]),
                    .bfp_hold_hi3(dummy_hi3),
                    .fold_out_valid(dummy_fov),
                    .int8_out_valid(pe_i8_v[t][r][c]),
                    .int8_acc0(pe_i8_a0[t][r][c]),
                    .int8_acc1(pe_i8_a1[t][r][c])
                );
                if (r == 1) begin : g_r1_hi3
                    assign pe_bfp_hi3[t][c] = dummy_hi3;
                end
                if ((r == 2) && ((c % 4) == 0)) begin : g_r2_fov
                    assign pe_fold_ov[t][c >> 2] = dummy_fov;
                end
            end
        end

        // 4 amortized 4x4 FP32 stripe accumulators per tile (local S0 fold taps -> zero tile muxes!)
        for (genvar cg = 0; cg < 4; cg = cg + 1) begin : grp_acc
            wire signed [37:0] sel_r0 = (grp_s_idx[1:0] == 2'd0) ? pe_bfp_s[t][0][cg*4+0] :
                                        (grp_s_idx[1:0] == 2'd1) ? pe_bfp_s[t][0][cg*4+1] :
                                        (grp_s_idx[1:0] == 2'd2) ? pe_bfp_s[t][0][cg*4+2] : pe_bfp_s[t][0][cg*4+3];
            wire signed [37:0] sel_r1 = (grp_s_idx[1:0] == 2'd0) ? pe_bfp_s[t][1][cg*4+0] :
                                        (grp_s_idx[1:0] == 2'd1) ? pe_bfp_s[t][1][cg*4+1] :
                                        (grp_s_idx[1:0] == 2'd2) ? pe_bfp_s[t][1][cg*4+2] : pe_bfp_s[t][1][cg*4+3];
            wire signed [37:0] sel_r2 = (grp_s_idx[1:0] == 2'd0) ? pe_bfp_s[t][2][cg*4+0] :
                                        (grp_s_idx[1:0] == 2'd1) ? pe_bfp_s[t][2][cg*4+1] :
                                        (grp_s_idx[1:0] == 2'd2) ? pe_bfp_s[t][2][cg*4+2] : pe_bfp_s[t][2][cg*4+3];
            wire signed [37:0] sel_r3 = (grp_s_idx[1:0] == 2'd0) ? pe_bfp_s[t][3][cg*4+0] :
                                        (grp_s_idx[1:0] == 2'd1) ? pe_bfp_s[t][3][cg*4+1] :
                                        (grp_s_idx[1:0] == 2'd2) ? pe_bfp_s[t][3][cg*4+2] : pe_bfp_s[t][3][cg*4+3];
            wire signed [37:0] sel_sum = (grp_s_idx[3:2] == 2'd0) ? sel_r0 :
                                         (grp_s_idx[3:2] == 2'd1) ? sel_r1 :
                                         (grp_s_idx[3:2] == 2'd2) ? sel_r2 : sel_r3;

            wire [7:0] ae_0 = bfp_cap_pulse ? a_exp_d[5][t][0] : scan_aexp[t][0];
            wire [7:0] ae_1 = bfp_cap_pulse ? a_exp_d[5][t][1] : scan_aexp[t][1];
            wire [7:0] ae_2 = bfp_cap_pulse ? a_exp_d[5][t][2] : scan_aexp[t][2];
            wire [7:0] ae_3 = bfp_cap_pulse ? a_exp_d[5][t][3] : scan_aexp[t][3];
            wire [7:0] sel_ae = (grp_exp_row == 2'd0) ? ae_0 :
                                (grp_exp_row == 2'd1) ? ae_1 :
                                (grp_exp_row == 2'd2) ? ae_2 : ae_3;

            wire [7:0] be_0 = bfp_cap_pulse ? b_exp_d[5][t][cg*4+0] : scan_bexp[t][cg*4+0];
            wire [7:0] be_1 = bfp_cap_pulse ? b_exp_d[5][t][cg*4+1] : scan_bexp[t][cg*4+1];
            wire [7:0] be_2 = bfp_cap_pulse ? b_exp_d[5][t][cg*4+2] : scan_bexp[t][cg*4+2];
            wire [7:0] be_3 = bfp_cap_pulse ? b_exp_d[5][t][cg*4+3] : scan_bexp[t][cg*4+3];
            wire [7:0] sel_be = (grp_be_csub == 2'd0) ? be_0 :
                                (grp_be_csub == 2'd1) ? be_1 :
                                (grp_be_csub == 2'd2) ? be_2 : be_3;

            wire [9:0] sel_esum = {2'b0, sel_ae} + {2'b0, sel_be} + (cur_scan_w4 ? 10'd3 : 10'd0);

            wire [2:0] sel_r1_hi3 = (cur_scan_idx[1:0] == 2'd0) ? pe_bfp_hi3[t][cg*4+0] :
                                    (cur_scan_idx[1:0] == 2'd1) ? pe_bfp_hi3[t][cg*4+1] :
                                    (cur_scan_idx[1:0] == 2'd2) ? pe_bfp_hi3[t][cg*4+2] : pe_bfp_hi3[t][cg*4+3];
            wire [7:0] sel_bsc    = (cur_scan_idx[1:0] == 2'd0) ? fold_sc_pend[t][cg*4+0] :
                                    (cur_scan_idx[1:0] == 2'd1) ? fold_sc_pend[t][cg*4+1] :
                                    (cur_scan_idx[1:0] == 2'd2) ? fold_sc_pend[t][cg*4+2] : fold_sc_pend[t][cg*4+3];

            assign f_in_neg[cg]  = sel_bsc[7];
            assign f_in_mant[cg] = sel_bsc[6:0];
            assign f_in_zero[cg] = (sel_be == 8'd0);
            assign f_in_raw1[cg] = $signed({sel_r1_hi3, sel_r1[37:18]});
            assign f_in_even[cg] = $signed(sel_r0[37:4]);

            always @(posedge clk) begin
                if (!rst_n) begin
                    f_s0_v[cg]    <= 1'b0;
                    f_s0_even[cg] <= 34'sd0;
                end else if (ENABLE_M1_FOLD != 0) begin
                    f_s0_v[cg]    <= fold_launch_v;
                    f_s0_even[cg] <= f_in_even[cg];
                end
                // Uses FF SR pin when !fold_launch_v or sc_zero -> keeps Role-2 DSP D-port 0 during non-fold!
                if (!rst_n || ((ENABLE_M1_FOLD != 0) && (!fold_launch_v || f_in_zero[cg])))
                    f_s0_raw1[cg] <= 23'sd0;
                else if (ENABLE_M1_FOLD != 0)
                    f_s0_raw1[cg] <= f_in_raw1[cg];
            end

            opennpu_bfp_stripe_fp32_acc u_acc (
                .clk, .rst_n,
                .in_valid(grp_acc_iv),
                .in_idx(grp_acc_idx),
                .in_first(cur_scan_tfirst),
                .in_tlast(cur_scan_tlast),
                .in_sum_s38(sel_sum),
                .in_exp_sum(sel_esum),
                .out_valid(col_acc_ov[t][cg]),
                .out_idx(col_acc_oidx[t][cg]),
                .out_tlast(col_acc_otlast[t][cg]),
                .out_nan_inf(col_acc_nan_inf[t*4 + cg]),
                .rd_row(acc_rd_row),
                .rd_c0(tile_fp32_rd[t][cg*4+0]),
                .rd_c1(tile_fp32_rd[t][cg*4+1]),
                .rd_c2(tile_fp32_rd[t][cg*4+2]),
                .rd_c3(tile_fp32_rd[t][cg*4+3])
            );
`ifndef SYNTHESIS
            always @(posedge clk) if (rst_n && (ENABLE_M1_FOLD != 0)) begin
                assert (pe_fold_ov[t][cg] === fold_acc_v)
                    else $fatal(1, "FOLD_LOCKSTEP: pe_fold_ov[%0d][%0d]=%b != fold_acc_v=%b", t, cg, pe_fold_ov[t][cg], fold_acc_v);
                assert (!(fold_acc_v && cur_scan_valid && !cur_scan_fold))
                    else $fatal(1, "FOLD_LOCKSTEP: fold_acc_v overlapped non-fold cur_scan_valid!");
                if (fold_launch_v)
                    assert (sel_r0[3:0] == 4'd0)
                        else $fatal(1, "FOLD_MATH: W4 even sum LSBs nonzero: %h", sel_r0);
            end
`endif
        end
    end

    // -------------------------------------------------------------------------
    // 3. MODE=2 (4x16x4K) Compact 1-Col x 3-Adder FP32 Reducer (ONLY 3 fast6 adders, -3.8K LUT!)
    // -------------------------------------------------------------------------
    wire        m2_in_valid;
    wire [3:0]  m2_in_col;
    reg         m2_st_v;
    reg  [31:0] m2_st_t0, m2_st_t1, m2_st_t2, m2_st_t3;
    wire [31:0] m2_fp32_out, m2_s01, m2_s23;
    wire        m2_ov01, m2_ov23, m2_fp32_ov;
    reg  [5:0]  m2_idx_p   [0:13];
    reg         m2_fp32_ov_r;
    (* dont_touch = "true" *) reg [31:0] m2_fp32_lo_r, m2_fp32_hi_r;
    reg  [31:0] m2_row_buf [0:14];

    always @(posedge clk) begin
        if (!rst_n) begin
            m2_st_v <= 1'b0;
            m2_st_t0 <= 32'd0; m2_st_t1 <= 32'd0; m2_st_t2 <= 32'd0; m2_st_t3 <= 32'd0;
        end else begin
            m2_st_v  <= m2_in_valid;
            m2_st_t0 <= tile_fp32_rd[0][m2_in_col];
            m2_st_t1 <= tile_fp32_rd[1][m2_in_col];
            m2_st_t2 <= tile_fp32_rd[2][m2_in_col];
            m2_st_t3 <= tile_fp32_rd[3][m2_in_col];
        end
    end

    opennpu_fp32_add_fast6 u_m2_a01 (.clk, .rst_n, .in_valid(m2_st_v), .in_ready(), .in_a(m2_st_t0), .in_b(m2_st_t1), .out_valid(m2_ov01), .out_ready(1'b1), .out_data(m2_s01));
    opennpu_fp32_add_fast6 u_m2_a23 (.clk, .rst_n, .in_valid(m2_st_v), .in_ready(), .in_a(m2_st_t2), .in_b(m2_st_t3), .out_valid(m2_ov23), .out_ready(1'b1), .out_data(m2_s23));
    opennpu_fp32_add_fast6 u_m2_af  (.clk, .rst_n, .in_valid(m2_ov01 && m2_ov23), .in_ready(), .in_a(m2_s01), .in_b(m2_s23), .out_valid(m2_fp32_ov), .out_ready(1'b1), .out_data(m2_fp32_out));

    // -------------------------------------------------------------------------
    // 4. Unified Streaming Tile Drain FSM + Shared 29-bit Per-Tile INT8 Readout Mux (100% unchanged!)
    // -------------------------------------------------------------------------
    localparam [2:0] D_IDLE     = 3'd0,
                     D_WAIT_BFP = 3'd1,
                     D_BFP_OUT  = 3'd2,
                     D_M2_BFP   = 3'd3,
                     D_I8_OUT   = 3'd4,
                     D_M2_I8    = 3'd5;

    reg [2:0] dstate;
    reg [1:0] d_mode;
    reg [1:0] d_tile;
    (* max_fanout = 64 *) reg [1:0] d_row;
    (* max_fanout = 64 *) reg d_hi;
    reg [5:0] m2_issue_idx;
    reg       m2_issuing;

    assign m2_in_valid = (dstate == D_M2_BFP) && m2_issuing;
    assign m2_in_col   = m2_issue_idx[3:0];
    assign acc_rd_row  = (dstate == D_M2_BFP) ? m2_issue_idx[5:4] : d_row;

    reg row_v, pair_v, sum_v;
    (* max_fanout = 64 *) reg [1:0] row_tile;
    reg [1:0] row_idx, pair_idx;
    reg row_hi, pair_hi;
    wire [511:0] row_selected, pair_result;
    for (genvar cc = 0; cc < 16; cc = cc + 1) begin : read_tree
        reg [31:0] lane [0:3];
        for (genvar tt = 0; tt < 4; tt = tt + 1) begin : local_row
            reg [28:0] part; always @* part = d_hi ? pe_i8_a1[tt][d_row][cc][28:0]
                                    : pe_i8_a0[tt][d_row][cc][28:0];
            always @(posedge clk)
                lane[tt] <= (dstate == D_BFP_OUT) ? tile_fp32_rd[tt][cc]
                                                  : {{3{part[28]}},part};
        end
        assign row_selected[cc*32+:32] = lane[row_tile];
        reg signed [29:0] pair01, pair23;
        always @(posedge clk) begin
            pair01 <= $signed(lane[0][28:0]) + $signed(lane[1][28:0]);
            pair23 <= $signed(lane[2][28:0]) + $signed(lane[3][28:0]);
        end
        wire signed [30:0] total = pair01 + pair23;
        assign pair_result[cc*32+:32] = {total[30],total};
    end
    always @(posedge clk) begin
        row_v    <= rst_n && (dstate == D_BFP_OUT || dstate == D_I8_OUT);
        pair_v   <= rst_n && (dstate == D_M2_I8);
        sum_v    <= rst_n && pair_v;
        row_tile <= d_tile;
        row_idx  <= d_row;
        row_hi   <= (dstate == D_I8_OUT || dstate == D_M2_I8) && d_hi;
        pair_idx <= row_idx;
        pair_hi  <= row_hi;
    end

    wire [1:0] m2_out_row = m2_idx_p[13][5:4];
    wire [3:0] m2_out_col = m2_idx_p[13][3:0];

    always @(posedge clk) begin
        if (!rst_n) begin
            dstate <= D_IDLE; d_mode <= 2'd0; d_tile <= 2'd0; d_row <= 2'd0; d_hi <= 1'b0;
            m2_issue_idx <= 6'd0; m2_issuing <= 1'b0;
            m2_fp32_ov_r <= 1'b0; m2_fp32_lo_r <= 32'd0; m2_fp32_hi_r <= 32'd0;
            result_valid <= 1'b0; result_tile <= 2'd0; result_row <= 2'd0;
            result_hi_half <= 1'b0; result_row_data <= 512'd0;
            for (integer i = 0; i < 14; i = i + 1) m2_idx_p[i]   <= 6'd0;
            for (integer i = 0; i < 15; i = i + 1) m2_row_buf[i] <= 32'd0;
        end else begin
            result_valid <= row_v || sum_v;
            if (row_v || sum_v) begin
                result_tile    <= sum_v ? 2'd0 : row_tile;
                result_row     <= sum_v ? pair_idx : row_idx;
                result_hi_half <= sum_v ? pair_hi : row_hi;
                result_row_data <= sum_v ? pair_result : row_selected;
            end
            m2_idx_p[0]  <= m2_issue_idx;
            for (integer i = 1; i < 14; i = i + 1) m2_idx_p[i] <= m2_idx_p[i-1];
            m2_fp32_ov_r <= m2_fp32_ov;
            m2_fp32_lo_r <= m2_fp32_out;
            m2_fp32_hi_r <= m2_fp32_out;

            case (dstate)
                D_IDLE: begin
                    if (bfp_cap_pulse && tlast_p[5]) begin
                        d_mode <= mode_p[5];
                        dstate <= D_WAIT_BFP;
                    end else if (i8_cap_pulse) begin
                        d_mode <= mode_p[5];
                        d_tile <= 2'd0; d_row <= 2'd0; d_hi <= 1'b0;
                        dstate <= (mode_p[5] == 2'd2) ? D_M2_I8 : D_I8_OUT;
                    end
                end
                D_WAIT_BFP: begin
                    if (col_acc_ov[0][0] && col_acc_otlast[0][0] &&
                        (col_acc_oidx[0][0] == (((ENABLE_M1_FOLD != 0) && (d_mode == 2'd3)) ? 4'd3 : 4'd15))) begin
                        d_tile <= 2'd0; d_row <= 2'd0; d_hi <= 1'b0;
                        if (d_mode == 2'd2) begin
                            m2_issue_idx <= 6'd0;
                            m2_issuing   <= 1'b1;
                            dstate       <= D_M2_BFP;
                        end else begin
                            dstate <= D_BFP_OUT;
                        end
                    end
                end
                D_BFP_OUT: begin
                    if (((ENABLE_M1_FOLD != 0) && (d_mode == 2'd3)) || (d_row == 2'd3)) begin
                        d_row <= 2'd0;
                        if (d_tile == 2'd3) dstate <= D_IDLE;
                        else                d_tile <= d_tile + 2'd1;
                    end else begin
                        d_row <= d_row + 2'd1;
                    end
                end
                D_M2_BFP: begin
                    if (m2_issuing) begin
                        if (m2_issue_idx == 6'd63) m2_issuing   <= 1'b0;
                        else                       m2_issue_idx <= m2_issue_idx + 6'd1;
                    end
                    if (m2_fp32_ov_r) begin
                        if (m2_out_col < 4'd8) begin
                            m2_row_buf[m2_out_col] <= m2_fp32_lo_r;
                        end else if (m2_out_col < 4'd15) begin
                            m2_row_buf[m2_out_col] <= m2_fp32_hi_r;
                        end else begin
                            result_valid   <= 1'b1;
                            result_tile    <= 2'd0;
                            result_row     <= m2_out_row;
                            result_hi_half <= 1'b0;
                            for (integer c = 0; c < 15; c = c + 1)
                                result_row_data[32*c+:32] <= m2_row_buf[c];
                            result_row_data[32*15+:32] <= m2_fp32_hi_r;
                            if (m2_out_row == 2'd3) dstate <= D_IDLE;
                        end
                    end
                end
                D_I8_OUT: begin
                    if (!d_hi) begin
                        d_hi <= 1'b1;
                    end else begin
                        d_hi <= 1'b0;
                        if (d_row == 2'd3) begin
                            d_row <= 2'd0;
                            if (d_tile == 2'd3) dstate <= D_IDLE;
                            else                d_tile <= d_tile + 2'd1;
                        end else begin
                            d_row <= d_row + 2'd1;
                        end
                    end
                end
                D_M2_I8: begin
                    if (!d_hi) begin
                        d_hi <= 1'b1;
                    end else begin
                        d_hi <= 1'b0;
                        if (d_row == 2'd3) dstate <= D_IDLE;
                        else               d_row  <= d_row + 2'd1;
                    end
                end
                default: dstate <= D_IDLE;
            endcase
        end
    end

`ifndef SYNTHESIS
    always @(posedge clk) if (rst_n) begin
        assert (!(row_v && sum_v));
        if (dstate == D_M2_BFP && m2_fp32_ov_r && m2_out_col == 15)
            assert (!row_v && !sum_v);
    end
`endif
    // H1: Sticky Inf/NaN detection across BOTH BFP/W4 tile inputs AND FP32 outputs (excludes INT8/INT32!)
    wire any_nan_inf_r0  = (|a_nan_vec) || (|b_nan_vec);
    wire any_out_nan_inf = (|col_acc_nan_inf) ||
                           ((dstate == D_M2_BFP) && m2_fp32_ov_r && (&m2_fp32_hi_r[30:23]));
    always @(posedge clk) begin
        if (!rst_n) begin
            nan_inf_flag <= 1'b0;
        end else if (k_valid_r0 && tfirst_r0 && sfirst_r0) begin
            nan_inf_flag <= any_nan_inf_r0;
        end else if ((k_valid_r0 && any_nan_inf_r0) || any_out_nan_inf) begin
            nan_inf_flag <= 1'b1;
        end
    end
endmodule
