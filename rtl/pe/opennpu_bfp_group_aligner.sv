`timescale 1ns/1ps
module opennpu_bfp_group_aligner #(
    parameter integer ENABLE_M1_FOLD = 1
) (
    input  wire               clk,
    input  wire               rst_n,
    input  wire               is_int8,
    input  wire               is_w4,
    input  wire [15:0]        in_raw16,     // BF16, or {w1_i8, w0_i8} in INT8, or {odd_w4_s8, 4'd0, w4_s4} in W4
    input  wire [15:0]        w4_scale_bf16,// BF16 group scale for W4-g32 mode (ignored when !is_w4)
    input  wire [7:0]         exp_blk,      // shared stripe max biased exponent for BF16 mode
    output reg  signed [15:0] out_s16,      // aligned Q2.14 (BFP/W4) or w0_i8 in [7:0] (INT8)
    output reg  signed [7:0]  out_b1_s8,    // w1_i8 (INT8) or raw odd w4_s8 (W4 fold; 0 in legacy W4/BF16)
    output reg                nan_inf_seen
);
    // BF16 -> Q2.14 alignment (rounded shift right)
    wire        bf_sgn  = in_raw16[15];
    wire [7:0]  bf_exp  = in_raw16[14:7];
    wire [6:0]  bf_mant = in_raw16[6:0];
    wire        bf_zero = (bf_exp == 8'd0);
    wire [8:0]  diff_e  = {1'b0, exp_blk} - {1'b0, bf_exp};
    wire        too_sm  = bf_zero || diff_e[8] || (diff_e[7:0] >= 8'd15);
    wire [3:0]  sh_amt  = diff_e[3:0];
    // 16-bit pre-shift value with 1 extra LSB for round-to-nearest: {1'b1, bf_mant, 8'd0}
    wire [15:0] raw_q15 = {1'b1, bf_mant, 8'd0};
    wire [15:0] sh_q15  = too_sm ? 16'd0 : (raw_q15 >> sh_amt);
    wire [14:0] mag_q14 = sh_q15[15:1] + {14'd0, sh_q15[0]};
    wire signed [15:0] bfp_q14 = bf_sgn ? -$signed({1'b0, mag_q14}) : $signed({1'b0, mag_q14});

    // Exact zero-DSP W4-g32 dequantization into Q2.14 (max |w4|=8, max mant=255 => 8*255*16 = 32,640 <= 32,767)
    wire signed [3:0]  w4_s4     = $signed(in_raw16[3:0]);
    wire               sc_zero   = (w4_scale_bf16[14:7] == 8'd0);
    wire               sc_neg    = w4_scale_bf16[15];
    wire signed [4:0]  w4_signed = sc_neg ? -$signed({w4_s4[3], w4_s4}) : $signed({w4_s4[3], w4_s4});
    wire signed [8:0]  sc_mant   = $signed({1'b0, 1'b1, w4_scale_bf16[6:0]}); // +128..+255
    (* use_dsp = "no" *) wire signed [13:0] w4_prod = sc_zero ? 14'sd0 : (w4_signed * sc_mant);
    // Shift left 4 -> exact Q2.14 aligned to exp_eff = sc_exp + 3!
    // Clamp +8*255*16=+32640 and -8*255*16=-32640 (never overflows signed 16-bit [-32768..+32767]!)
    wire signed [15:0] w4_q14    = {w4_prod[11:0], 4'b0000};

    wire        bf_nan_inf = !is_int8 && !is_w4 && (bf_exp == 8'hff);
    wire        w4_nan_inf = !is_int8 &&  is_w4 && (w4_scale_bf16[14:7] == 8'hff);

    always @(posedge clk) begin
        if (!rst_n) begin
            out_s16      <= 16'sd0;
            out_b1_s8    <= 8'sd0;
            nan_inf_seen <= 1'b0;
        end else if (is_int8) begin
            out_s16      <= {{8{in_raw16[7]}}, in_raw16[7:0]};
            out_b1_s8    <= $signed(in_raw16[15:8]);
            nan_inf_seen <= 1'b0;
        end else if (is_w4) begin
            out_s16      <= w4_q14;
            out_b1_s8    <= (ENABLE_M1_FOLD != 0) ? $signed(in_raw16[15:8]) : 8'sd0;
            nan_inf_seen <= w4_nan_inf;
        end else begin
            out_s16      <= bfp_q14;
            // When ENABLE_M1_FOLD!=0, top-level b1_tile_r/b1_r1_tile_r SR-clear out_b1_s8 when unused -> 0 LUTs here!
            out_b1_s8    <= (ENABLE_M1_FOLD != 0) ? $signed(in_raw16[15:8]) : 8'sd0;
            nan_inf_seen <= bf_nan_inf;
        end
    end
endmodule
