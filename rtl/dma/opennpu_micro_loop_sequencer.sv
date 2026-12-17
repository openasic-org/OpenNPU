`timescale 1ns/1ps
module opennpu_micro_loop_sequencer (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         clear,
    input  wire         enable,
    input  wire [511:0] win_beats,
    input  wire [2:0]   avail_beats,
    input  wire         stream_end,
    output reg  [2:0]   consume_beats,
    output wire         cmd_valid,
    input  wire         cmd_ready,
    output wire [511:0] cmd,
    output wire         pending,
    output reg          error,
    output wire         partial_literal
);
    reg [511:0] previous;
    reg [511:0] row_base;
    reg         loop_is_2d;
    reg [8:0]   loops_left;     // 1D: remaining count; 2D: inner_rem (0..255)
    reg [7:0]   inner_cfg_m1;   // 2D: inner_count - 1 (0..255)
    reg [7:0]   outer_rem;      // 2D: remaining outer rows (0..255)
    reg         have_template, full;
    reg [3:0]   in_idx  [0:2];
    reg [31:0]  in_str  [0:2];
    reg [1:0]   in_edits;
    reg [3:0]   out_idx [0:2];
    reg [31:0]  out_str [0:2];
    reg [1:0]   out_edits;
    reg         pingpong_en;

    wire [127:0] b0 = win_beats[127:0];
    wire [127:0] b1 = win_beats[255:128];
    wire [127:0] b2 = win_beats[383:256];
    wire [127:0] b3 = win_beats[511:384];

    wire active_loop = loop_is_2d ? ((loops_left != 9'd0) || (outer_rem != 8'd0)) : (loops_left != 9'd0);
    wire pop         = cmd_valid && cmd_ready;
    wire slot_free   = (!full || cmd_ready);

    wire lit_pkt    = (b0[63:60] == 4'd0);
    wire [2:0] lit_need = {1'b0, b0[59:58]} + 3'd1;
    wire loop1d_pkt = (b0[63:58] == 6'd32);
    wire loop2d_pkt = (b0[63:58] == 6'd33);

    wire malformed_1d = !have_template || (|b0[57:56]) || (|b0[47:46]) ||
                        ((b0[45:44] >= 2'd2) && (b0[35:32] == b0[39:36])) ||
                        ((b0[45:44] == 2'd3) && (b0[35:32] == b0[43:40] || b0[39:36] == b0[43:40]));

    wire malformed_2d_b0 = !have_template || (|b0[57:56]) ||
                           ((b0[55:48] == 8'd0) && (b0[47:40] == 8'd0));

    wire [1:0] d2_in_edits  = b0[39:38];
    wire [1:0] d2_out_edits = b0[37:36];
    wire [3:0] d2_in0       = b0[35:32];
    wire [3:0] d2_in1       = b1[3:0];
    wire [3:0] d2_in2       = b1[7:4];
    wire [3:0] d2_out0      = b1[11:8];
    wire [3:0] d2_out1      = b1[15:12];
    wire [3:0] d2_out2      = b1[19:16];
    wire dup_in_2d  = ((d2_in_edits >= 2'd2) && (d2_in0 == d2_in1)) ||
                      ((d2_in_edits == 2'd3) && (d2_in0 == d2_in2 || d2_in1 == d2_in2));
    wire dup_out_2d = ((d2_out_edits >= 2'd2) && (d2_out0 == d2_out1)) ||
                      ((d2_out_edits == 2'd3) && (d2_out0 == d2_out2 || d2_out1 == d2_out2));
    wire malformed_2d_b1 = (|b1[31:21]) || dup_in_2d || dup_out_2d;

    wire can_take = enable && !error && !active_loop && slot_free && (avail_beats != 3'd0);

    always @* begin
        consume_beats = 3'd0;
        if (enable && error) begin
            consume_beats = avail_beats;
        end else if (can_take) begin
            if (lit_pkt) begin
                if (avail_beats >= lit_need) consume_beats = lit_need;
            end else if (loop1d_pkt) begin
                consume_beats = 3'd1;
            end else if (loop2d_pkt) begin
                if (malformed_2d_b0)        consume_beats = 3'd1;
                else if (avail_beats >= 3'd2) consume_beats = 3'd2;
            end else begin
                consume_beats = 3'd1;
            end
        end
    end

    wire [2:0] need_beats = lit_pkt ? lit_need :
                            (loop2d_pkt && !malformed_2d_b0) ? 3'd2 : 3'd1;
    assign cmd             = previous;
    assign cmd_valid       = enable && full && !error;
    assign pending         = enable && !error && (full || active_loop);
    assign partial_literal = enable && !error && !active_loop && stream_end &&
                             (avail_beats != 3'd0) && (avail_beats < need_beats);

    function automatic [3:0] swap_pair(input [3:0] g);
        swap_pair = {g[1:0], g[3:2]};
    endfunction

    // Unified single 3-adder step engine shared across active inner/outer & zero-bubble 1D/2D start
    wire use_outer_active = active_loop && loop_is_2d && (loops_left == 9'd0);
    wire use_new_1d       = !active_loop && loop1d_pkt;
    wire use_new_2d_outer = !active_loop && loop2d_pkt && (b0[55:48] == 8'd0);

    reg [511:0] step_base;
    reg [1:0]   step_edits;
    reg [3:0]   step_idx [0:2];
    reg [31:0]  step_str [0:2];
    reg         step_pp;
    reg [511:0] step_rec;

    always @* begin
        if (active_loop) begin
            if (use_outer_active) begin
                step_base   = row_base;
                step_edits  = out_edits;
                step_idx[0] = out_idx[0]; step_idx[1] = out_idx[1]; step_idx[2] = out_idx[2];
                step_str[0] = out_str[0]; step_str[1] = out_str[1]; step_str[2] = out_str[2];
                step_pp     = pingpong_en;
            end else begin
                step_base   = previous;
                step_edits  = in_edits;
                step_idx[0] = in_idx[0]; step_idx[1] = in_idx[1]; step_idx[2] = in_idx[2];
                step_str[0] = in_str[0]; step_str[1] = in_str[1]; step_str[2] = in_str[2];
                step_pp     = loop_is_2d && pingpong_en;
            end
        end else if (use_new_1d) begin
            step_base   = previous;
            step_edits  = b0[45:44];
            step_idx[0] = b0[35:32]; step_idx[1] = b0[39:36]; step_idx[2] = b0[43:40];
            step_str[0] = b0[31:0];  step_str[1] = b0[95:64]; step_str[2] = b0[127:96];
            step_pp     = 1'b0;
        end else if (use_new_2d_outer) begin
            step_base   = previous;
            step_edits  = d2_out_edits;
            step_idx[0] = d2_out0;   step_idx[1] = d2_out1;   step_idx[2] = d2_out2;
            step_str[0] = b1[63:32]; step_str[1] = b1[95:64]; step_str[2] = b1[127:96];
            step_pp     = b1[20];
        end else begin
            step_base   = previous;
            step_edits  = d2_in_edits;
            step_idx[0] = d2_in0;    step_idx[1] = d2_in1;    step_idx[2] = d2_in2;
            step_str[0] = b0[31:0];  step_str[1] = b0[95:64]; step_str[2] = b0[127:96];
            step_pp     = b1[20];
        end

        step_rec = step_base;
        for (integer i = 0; i < 3; i = i + 1) begin
            if (i < int'(step_edits))
                step_rec[32*step_idx[i] +: 32] = step_base[32*step_idx[i] +: 32] + step_str[i];
        end
        if (step_pp) begin
            step_rec[51:48] = swap_pair(previous[51:48]);
            step_rec[55:52] = swap_pair(previous[55:52]);
        end
    end

    always @(posedge clk) begin
        if (!rst_n || clear) begin
            have_template <= 1'b0;
            loop_is_2d    <= 1'b0;
            loops_left    <= 9'd0;
            inner_cfg_m1  <= 8'd0;
            outer_rem     <= 8'd0;
            full          <= 1'b0;
            error         <= 1'b0;
            in_edits      <= 2'd0;
            out_edits     <= 2'd0;
            pingpong_en   <= 1'b0;
            row_base      <= 512'd0;
            previous      <= 512'd0;
            for (integer i = 0; i < 3; i = i + 1) begin
                in_idx[i]  <= 4'd0; in_str[i]  <= 32'd0;
                out_idx[i] <= 4'd0; out_str[i] <= 32'd0;
            end
        end else if (enable) begin
            if (pop) full <= 1'b0;

            if (!error && active_loop && slot_free) begin
                if (!loop_is_2d || (loops_left != 9'd0)) begin
                    previous   <= step_rec;
                    loops_left <= loops_left - 9'd1;
                    full       <= 1'b1;
                end else begin
                    row_base   <= step_rec;
                    previous   <= step_rec;
                    outer_rem  <= outer_rem - 8'd1;
                    loops_left <= {1'b0, inner_cfg_m1};
                    full       <= 1'b1;
                end
            end else if (can_take) begin
                if (lit_pkt) begin
                    if (avail_beats >= lit_need) begin
                        previous <= {
                            (lit_need >= 3'd4) ? b3 : 128'd0,
                            (lit_need >= 3'd3) ? b2 : 128'd0,
                            (lit_need >= 3'd2) ? b1 : 128'd0,
                            b0[127:64], 6'b0, b0[57:0]
                        };
                        full          <= 1'b1;
                        have_template <= 1'b1;
                    end
                end else if (loop1d_pkt) begin
                    if (malformed_1d) begin
                        error <= 1'b1;
                    end else begin
                        loop_is_2d  <= 1'b0;
                        pingpong_en <= 1'b0;
                        loops_left  <= {1'b0, b0[55:48]}; // 1st iteration emitted now!
                        outer_rem   <= 8'd0;
                        in_edits    <= b0[45:44];
                        in_idx[0]   <= b0[35:32];
                        in_idx[1]   <= b0[39:36];
                        in_idx[2]   <= b0[43:40];
                        in_str[0]   <= b0[31:0];
                        in_str[1]   <= b0[95:64];
                        in_str[2]   <= b0[127:96];
                        previous    <= step_rec;
                        full        <= 1'b1;
                    end
                end else if (loop2d_pkt) begin
                    if (malformed_2d_b0) begin
                        error <= 1'b1;
                    end else if (avail_beats >= 3'd2) begin
                        if (malformed_2d_b1) begin
                            error <= 1'b1;
                        end else begin
                            loop_is_2d   <= 1'b1;
                            inner_cfg_m1 <= b0[55:48];
                            in_edits     <= d2_in_edits;
                            out_edits    <= d2_out_edits;
                            in_idx[0]    <= d2_in0;
                            in_idx[1]    <= d2_in1;
                            in_idx[2]    <= d2_in2;
                            in_str[0]    <= b0[31:0];
                            in_str[1]    <= b0[95:64];
                            in_str[2]    <= b0[127:96];
                            out_idx[0]   <= d2_out0;
                            out_idx[1]   <= d2_out1;
                            out_idx[2]   <= d2_out2;
                            out_str[0]   <= b1[63:32];
                            out_str[1]   <= b1[95:64];
                            out_str[2]   <= b1[127:96];
                            pingpong_en  <= b1[20];
                            previous     <= step_rec;
                            full         <= 1'b1;
                            if (b0[55:48] != 8'd0) begin
                                row_base   <= previous;
                                loops_left <= {1'b0, b0[55:48]} - 9'd1;
                                outer_rem  <= b0[47:40];
                            end else begin
                                row_base   <= step_rec;
                                loops_left <= 9'd0;
                                outer_rem  <= b0[47:40] - 8'd1;
                            end
                        end
                    end
                end else begin
                    error <= 1'b1;
                end
            end
        end
    end
endmodule
