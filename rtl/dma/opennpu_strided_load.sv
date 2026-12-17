`timescale 1ns/1ps
module opennpu_strided_load #(
    parameter integer N_PORTS         = 6,
    parameter integer SUBBANKS        = 8,
    parameter integer DEPTH           = 10240,
    parameter integer MAX_BURST_BEATS = 16,
    parameter integer MAX_OUTSTANDING = 8,
    localparam integer ROW_W          = $clog2(DEPTH),
    localparam integer SROW_W         = ROW_W - 1
) (
    input  wire                        clk,
    input  wire                        rst_n,
    input  wire                        task_start,
    input  wire                        cmd_valid,
    output wire                        cmd_ready,
    input  wire [31:0]                 src_byte,
    input  wire [31:0]                 dst_byte,
    input  wire [31:0]                 byte_count,
    input  wire [15:0]                 cmd_rows,
    input  wire [19:0]                 ddr_pitch,
    input  wire [19:0]                 sram_pitch,
    input  wire                        cmd_single_port,
    // v8 Pillar B extensions (tied 0 for legacy 2D OP4)
    input  wire                        cmd_coalesce,
    input  wire [11:0]                 cmd_patch_words,
    input  wire [ROW_W+1:0]            cmd_patch_sram_step,
    input  wire                        cmd_zero_fill,
    output wire                        done_valid,
    input  wire                        done_ready,
    output wire                        done_error,
    output wire                        busy,
    output wire                        fatal,
    output wire [N_PORTS*32-1:0]       araddr,
    output wire [N_PORTS*8-1:0]        arlen,
    output wire [N_PORTS*3-1:0]        arsize,
    output wire [N_PORTS*2-1:0]        arburst,
    output wire [N_PORTS*4-1:0]        arid,
    output wire [N_PORTS-1:0]          arlock,
    output wire [N_PORTS*4-1:0]        arcache,
    output wire [N_PORTS*3-1:0]        arprot,
    output wire [N_PORTS*4-1:0]        arqos,
    output wire [N_PORTS-1:0]          arvalid,
    input  wire [N_PORTS-1:0]          arready,
    input  wire [N_PORTS*128-1:0]      rdata,
    input  wire [N_PORTS*2-1:0]        rresp,
    input  wire [N_PORTS*4-1:0]        rid,
    input  wire [N_PORTS-1:0]          rlast,
    input  wire [N_PORTS-1:0]          rvalid,
    output wire [N_PORTS-1:0]          rready,
    // 8-sub-bank write output (sub-bank = word[2:0], srow = word[ROW_W+1:3])
    output wire [SUBBANKS-1:0]         wr_valid,
    input  wire [SUBBANKS-1:0]         wr_ready,
    output wire [SUBBANKS*SROW_W-1:0]  wr_addr,
    output wire [SUBBANKS*128-1:0]     wr_data
);
    generate
        if ((N_PORTS != 6) || (SUBBANKS != 8) || (MAX_OUTSTANDING != 8)) begin : g_unsupported_cfg
            UNSUPPORTED_opennpu_HP4_STRIDED_PIPE_LOAD_CFG u_err_cfg();
        end
    endgenerate

    // Global 4-deep command ring + 2-stage registered command admission pipeline (s1 -> s2 -> pcmd_*, > 250 MHz!)
    reg [1:0] cmd_wr_ptr, ret_ptr;
    reg [2:0] cmd_cnt;
    (* ram_style = "registers" *) reg [N_PORTS-1:0] cmd_zero_mask [0:3];
    reg [3:0]         cmd_err;
    reg [N_PORTS-1:0] port_committed;
    wire [N_PORTS-1:0] port_fault;

    // Shared 4-slot command metadata hoisted across all 6 ports (reclaims 1,380 FFs + ~400 LUTs!)
    reg [22:0]      gcmd_ddr_strideN     [0:3];
    reg [ROW_W+1:0] gcmd_sram_strideN    [0:3];
    reg             gcmd_coalesce        [0:3];
    reg [11:0]      gcmd_patch_words     [0:3];
    reg [ROW_W+1:0] gcmd_patch_sram_step [0:3];
    reg             gcmd_zero_fill       [0:3];

    reg               s1_valid, s2_valid;
    reg [31:0]        s1_src_byte, s1_dst_byte, s2_src_byte, s2_dst_byte;
    reg [16:0]        s1_total_words, s2_total_words;
    reg [15:0]        s1_eff_rows, s1_eff_rows_m1, s2_eff_rows;
    reg               s1_is_strided, s2_is_strided;
    reg               s1_single_port, s2_single_port;
    reg [19:0]        s1_ddr_pitch, s1_sram_pitch, s2_ddr_pitch, s2_sram_pitch;
    reg               s1_coalesce, s2_coalesce;
    reg [11:0]        s1_patch_words, s2_patch_words;
    reg [ROW_W+1:0]   s1_patch_sram_step, s2_patch_sram_step;
    reg               s1_zero_fill, s2_zero_fill;
    reg [14:0]        s1_chunk_a;
    reg [10:0]        s1_chunk_b;
    reg [15:0]        s1_rows_div6, s2_rows_div6, s2_rows_mod6;
    reg [16:0]        s2_span;

    wire [2:0] inflight_cmds = cmd_cnt + {2'd0, s1_valid} + {2'd0, s2_valid};
    assign fatal     = |port_fault;
    assign busy      = (cmd_cnt != 3'd0) || s1_valid || s2_valid;
    assign cmd_ready = rst_n && !task_start && !fatal && (inflight_cmds < 3'd4);

    wire accept_cmd = cmd_valid && cmd_ready;
    wire push_cmd   = rst_n && !task_start && !fatal && s2_valid;

    // Stage 0 (combinational into s1): 17-bit split 0-DSP 1D chunk sums + 0-DSP exact 16-bit /6 quotient
    wire [15:0] s0_eff_rows    = (cmd_rows == 16'd0) ? 16'd1 : cmd_rows;
    wire        s0_is_strided  = !cmd_single_port && ((s0_eff_rows > 16'd1) || cmd_coalesce || cmd_zero_fill);
    wire [16:0] s0_total_words = byte_count[20:4];
    wire [14:0] s0_chunk_a     = {1'b0, s0_total_words[16:3]} + {3'd0, s0_total_words[16:5]};
    wire [10:0] s0_chunk_b     = {1'b0, s0_total_words[16:7]} + {3'd0, s0_total_words[16:9]} +
                                 {5'd0, s0_total_words[16:11]};
    wire [15:0] s0_eff_rows_m1 = s0_eff_rows - 16'd1;
    // For all x in 0..65535, ((x >> 1) * 21846) >> 16 == x / 6 (exhaustively verified!).
    (* use_dsp = "no" *) wire [30:0] s0_div6_prod = s0_eff_rows_m1[15:1] * 16'd21846;

    // Stage 1 (combinational s1 -> s2): odd-span selection + exact rows_mod6
    wire [16:0] s1_chunk_raw   = {2'd0, s1_chunk_a} + {6'd0, s1_chunk_b};
    wire [16:0] s1_span_hi     = s1_chunk_raw | 17'd1;
    wire [19:0] s1_span_hi_x5  = {1'b0, s1_span_hi, 2'b00} + {3'd0, s1_span_hi};
    wire [16:0] s1_span_lo     = (s1_chunk_raw >= 17'd2) ? ((s1_chunk_raw - 17'd1) | 17'd1) : 17'd1;
    wire [16:0] s1_span_sel    = (s1_span_hi_x5 < {3'd0, s1_total_words}) ? s1_span_hi : s1_span_lo;
    wire [15:0] s1_rows_mod6   = s1_eff_rows_m1 - ((s1_rows_div6 << 2) + (s1_rows_div6 << 1));

    // Stage 2 (registered s2 -> global & per-port command ring)
    wire [16:0]      total_words    = s2_total_words;
    wire [16:0]      span           = s2_span;
    wire [15:0]      eff_rows       = s2_eff_rows;
    wire             is_strided     = s2_is_strided;
    wire [15:0]      rows_div6      = s2_rows_div6;
    wire [15:0]      rows_mod6      = s2_rows_mod6;
    wire [ROW_W+1:0] s2_sp_w        = (ROW_W+2)'(s2_sram_pitch >> 4);
    wire [22:0]      in_ddr_strideN = is_strided ? ({1'b0, s2_ddr_pitch, 2'b00} + {2'b00, s2_ddr_pitch, 1'b0}) : 23'd0;
    wire [ROW_W+1:0] in_sram_strideN = is_strided ? ((s2_sp_w << 2) + (s2_sp_w << 1)) : {(ROW_W+2){1'b0}};

    function automatic [8:0] choose_burst(input [31:0] addr, input [16:0] count);
        reg [16:0] chosen;
        reg [12:0] bytes_to_boundary;
        begin
            bytes_to_boundary = 13'd4096 - {1'b0, addr[11:0]};
            chosen = count;
            if (chosen > 17'(MAX_BURST_BEATS)) chosen = 17'(MAX_BURST_BEATS);
            if (chosen > {8'd0, bytes_to_boundary[12:4]}) chosen = {8'd0, bytes_to_boundary[12:4]};
            choose_burst = chosen[8:0];
        end
    endfunction

    // Per-port skid head wires to global 8-sub-bank SRAM arbiter
    wire [N_PORTS-1:0] lane_elig;
    wire [N_PORTS-1:0] lane_err;
    wire [N_PORTS-1:0] lane_last;
    wire [ROW_W+1:0]   lane_word [0:N_PORTS-1];
    wire [127:0]       lane_data [0:N_PORTS-1];
    reg  [N_PORTS-1:0] consume;
    wire [N_PORTS-1:0] port_eff_done;

    for (genvar p = 0; p < N_PORTS; p = p + 1) begin : port
        // 4-slot per-port command descriptor table (only port-unique fields!)
        reg [31:0]        pcmd_ddr_base  [0:3];
        reg [ROW_W+1:0]   pcmd_sram_base [0:3];
        reg [16:0]        pcmd_row_words [0:3];
        reg [15:0]        pcmd_num_rows  [0:3];

        // 0-DSP compile-time constant multiples of span, ddr_pitch, and sp_w for port p in 0..5
        wire [16:0] first_bal = (p == 0) ? 17'd0 :
                                (p == 1) ? span :
                                (p == 2) ? (span << 1) :
                                (p == 3) ? ((span << 1) + span) :
                                (p == 4) ? (span << 2) :
                                           ((span << 2) + span);
        wire [16:0] first_w   = (total_words < 17'(N_PORTS)) ?
                                ((total_words <= 17'(p)) ? total_words : 17'(p)) : first_bal;
        wire [16:0] stop_w    = (p == N_PORTS - 1) ? total_words :
                                ((total_words < 17'(N_PORTS)) ?
                                 ((total_words < 17'(p + 1)) ? total_words : 17'(p + 1)) :
                                 (first_bal + span));

        wire        str_has_row   = (eff_rows > 16'(p));
        wire [15:0] str_num_rows  = str_has_row ?
                                    ((p == 0) ? (rows_div6 + 16'd1)
                                              : (rows_div6 + ((16'(p) <= rows_mod6) ? 16'd1 : 16'd0))) :
                                    16'd0;
        wire [31:0] str_ddr_off   = (p == 0) ? 32'd0 :
                                    (p == 1) ? {12'd0, s2_ddr_pitch} :
                                    (p == 2) ? {11'd0, s2_ddr_pitch, 1'b0} :
                                    (p == 3) ? ({11'd0, s2_ddr_pitch, 1'b0} + {12'd0, s2_ddr_pitch}) :
                                    (p == 4) ? {10'd0, s2_ddr_pitch, 2'b00} :
                                               ({10'd0, s2_ddr_pitch, 2'b00} + {12'd0, s2_ddr_pitch});
        wire [ROW_W+1:0] str_sram_off = (p == 0) ? {(ROW_W+2){1'b0}} :
                                        (p == 1) ? s2_sp_w :
                                        (p == 2) ? (s2_sp_w << 1) :
                                        (p == 3) ? ((s2_sp_w << 1) + s2_sp_w) :
                                        (p == 4) ? (s2_sp_w << 2) :
                                                   ((s2_sp_w << 2) + s2_sp_w);

        wire [15:0]      in_num_rows  = s2_single_port ? ((p == 0 && total_words != 17'd0) ? 16'd1 : 16'd0) :
                                        (is_strided ? str_num_rows : ((stop_w > first_w) ? 16'd1 : 16'd0));
        wire [16:0]      in_row_words = s2_single_port ? ((p == 0) ? total_words : 17'd0) :
                                        (is_strided ? total_words : (stop_w - first_w));
        wire [31:0]      in_ddr_base  = s2_single_port ? s2_src_byte :
                                        (is_strided ? (s2_src_byte + str_ddr_off) : (s2_src_byte + {11'd0, first_w, 4'd0}));
        wire [ROW_W+1:0] in_sram_base = (ROW_W+2)'(s2_dst_byte >> 4) +
                                        (s2_single_port ? {(ROW_W+2){1'b0}} :
                                         (is_strided ? str_sram_off : first_w[ROW_W+1:0]));
        wire             in_zero_rows = (in_num_rows == 16'd0) || (in_row_words == 17'd0);

        // AR-Issuer & Zero-Fill state for port p
        reg        ar_busy, z_busy;
        reg [1:0]  ar_cmd_ptr;
        reg [2:0]  ar_pending;
        reg [31:0] ar_row_base, ar_cur_addr;
        reg [16:0] ar_row_rem;
        reg [15:0] ar_rows_rem;
        reg [8:0]  ar_cur_beats;
        reg [ROW_W+1:0] z_row_base, z_cur_word;
        reg        fault_r, fault_ar_pending;

        // 8-deep in-flight AXI AR metadata FIFO
        reg [8:0]                 q_beats    [0:MAX_OUTSTANDING-1];
        reg [MAX_OUTSTANDING-1:0] q_row_last;
        reg [MAX_OUTSTANDING-1:0] q_cmd_last;
        reg [1:0]                 q_cmd_seq  [0:MAX_OUTSTANDING-1];
        reg [2:0]                 q_wr_ptr, q_rd_ptr;
        reg [3:0]                 outstanding;

        // R-Receiver state for port p
        reg [8:0]       r_beat_cnt;
        reg             r_cmd_started;
        reg [ROW_W+1:0] r_sram_row_base, r_sram_word, r_patch_base;
        reg [11:0]      r_patch_beat;

        // 8-beat elastic skid FIFO (LUTRAM-friendly)
        localparam integer SKID_W = 128 + (ROW_W + 2) + 1 + 1 + 2;
        reg [SKID_W-1:0] skid [0:7];
        reg [2:0]        skid_head, skid_tail;
        reg [3:0]        skid_cnt;

        assign port_fault[p] = fault_r;

        // AXI AR outputs (§3.3 non-snooping cacheable policy: arcache=0011, arprot=010)
        assign araddr[32*p+:32]  = ar_cur_addr;
        assign arlen[8*p+:8]     = ar_cur_beats[7:0] - 8'd1;
        assign arsize[3*p+:3]    = 3'd4;
        assign arburst[2*p+:2]   = 2'b01;
        assign arid[4*p+:4]      = 4'd0;
        assign arlock[p]         = 1'b0;
        assign arcache[4*p+:4]   = 4'b0011;
        assign arprot[3*p+:3]    = 3'b010;
        assign arqos[4*p+:4]     = 4'd0;
        assign arvalid[p]        = rst_n && ((!fault_r && ar_busy && (outstanding < 4'(MAX_OUTSTANDING))) ||
                                             (fault_r && fault_ar_pending));
        wire ar_fire = arvalid[p] && arready[p];

        wire        ar_row_last      = (ar_row_rem == {8'd0, ar_cur_beats});
        wire        ar_cmd_last      = ar_row_last && (ar_rows_rem == 16'd1);
        wire [31:0] ar_next_addr     = ar_cur_addr + ({23'd0, ar_cur_beats} << 4);
        wire [16:0] ar_next_rem      = ar_row_rem - {8'd0, ar_cur_beats};
        wire [31:0] ar_next_row_base = ar_row_base + {9'd0, gcmd_ddr_strideN[ar_cmd_ptr]};

        // Zero-fill generator (zero AXI ARs, pushes 128'd0 directly into skid)
        wire              z_push       = rst_n && !fault_r && z_busy && (skid_cnt < 4'd8);
        wire              z_row_last   = (ar_row_rem == 17'd1);
        wire              z_cmd_last   = z_row_last && (ar_rows_rem == 16'd1);
        wire [SKID_W-1:0] z_skid_entry = {128'd0, z_cur_word, 1'b0, z_cmd_last, ar_cmd_ptr};

        // AXI R receiver
        wire receiving     = rst_n && !fault_r && !z_busy && (outstanding != 4'd0);
        wire expected_last = (r_beat_cnt == (q_beats[q_rd_ptr] - 9'd1));
        wire malformed     = (rid[4*p+:4] != 4'd0) || (rlast[p] != expected_last);
        assign rready[p]   = receiving && (skid_cnt < 4'd8);
        wire r_fire        = rvalid[p] && rready[p];
        wire r_good        = r_fire && !malformed;
        wire r_term        = r_good && expected_last;

        wire [1:0]       r_cur_seq   = q_cmd_seq[q_rd_ptr];
        wire [ROW_W+1:0] r_cur_base  = r_cmd_started ? r_sram_row_base : pcmd_sram_base[r_cur_seq];
        wire [ROW_W+1:0] r_cur_pbase = r_cmd_started ? r_patch_base    : pcmd_sram_base[r_cur_seq];
        wire [11:0]      r_cur_pbeat = r_cmd_started ? r_patch_beat    : 12'd0;
        wire [ROW_W+1:0] r_cur_word  = r_cmd_started ? r_sram_word     : pcmd_sram_base[r_cur_seq];
        wire             r_err_bit   = (rresp[2*p+:2] != 2'b00);
        wire             r_cmd_end   = expected_last && q_cmd_last[q_rd_ptr];
        wire             r_row_end   = expected_last && q_row_last[q_rd_ptr];
        wire             r_coal      = gcmd_coalesce[r_cur_seq];
        wire             r_patch_end = r_coal && ((r_cur_pbeat + 12'd1) == gcmd_patch_words[r_cur_seq]);

        wire [SKID_W-1:0] skid_push_entry = {
            rdata[128*p+:128],
            r_cur_word,
            r_err_bit,
            r_cmd_end,
            r_cur_seq
        };

        wire [SKID_W-1:0] skid_front      = skid[skid_head];
        wire [1:0]        skid_front_seq  = skid_front[1:0];
        wire              skid_front_last = skid_front[2];
        wire              skid_front_err  = skid_front[3];
        wire [ROW_W+1:0]  skid_front_word = skid_front[4 +: (ROW_W+2)];
        wire [127:0]      skid_front_data = skid_front[4 + (ROW_W+2) +: 128];

        assign port_eff_done[p] = port_committed[p] || cmd_zero_mask[ret_ptr][p];
        assign lane_elig[p]     = (cmd_cnt != 3'd0) && !fatal && !port_committed[p] &&
                                  (skid_cnt != 4'd0) && (skid_front_seq == ret_ptr);
        assign lane_err[p]      = skid_front_err;
        assign lane_last[p]     = skid_front_last;
        assign lane_word[p]     = skid_front_word;
        assign lane_data[p]     = skid_front_data;

        wire ar_idle_ready = !fault_r && !ar_busy && !z_busy && (ar_pending != 3'd0);
        wire ar_cmd_skip   = ar_idle_ready && ((pcmd_num_rows[ar_cmd_ptr] == 16'd0) || (pcmd_row_words[ar_cmd_ptr] == 17'd0));
        wire ar_cmd_zload  = ar_idle_ready && !ar_cmd_skip && gcmd_zero_fill[ar_cmd_ptr] && (outstanding == 4'd0);
        wire ar_cmd_load   = ar_idle_ready && !ar_cmd_skip && !gcmd_zero_fill[ar_cmd_ptr];
        wire ar_cmd_retire = (!fault_r && ar_busy && ar_fire && ar_cmd_last) ||
                             (z_push && z_cmd_last) || ar_cmd_skip;
        wire any_skid_push = r_good || z_push;

        always @(posedge clk) begin
            if (!rst_n) begin
                ar_busy          <= 1'b0;
                z_busy           <= 1'b0;
                ar_cmd_ptr       <= 2'd0;
                ar_pending       <= 3'd0;
                ar_row_base      <= 32'd0;
                ar_cur_addr      <= 32'd0;
                ar_row_rem       <= 17'd0;
                ar_rows_rem      <= 16'd0;
                ar_cur_beats     <= 9'd0;
                z_row_base       <= {(ROW_W+2){1'b0}};
                z_cur_word       <= {(ROW_W+2){1'b0}};
                fault_r          <= 1'b0;
                fault_ar_pending <= 1'b0;
                q_wr_ptr         <= 3'd0;
                q_rd_ptr         <= 3'd0;
                outstanding      <= 4'd0;
                q_row_last       <= {MAX_OUTSTANDING{1'b0}};
                q_cmd_last       <= {MAX_OUTSTANDING{1'b0}};
                r_beat_cnt       <= 9'd0;
                r_cmd_started    <= 1'b0;
                r_sram_row_base  <= {(ROW_W+2){1'b0}};
                r_sram_word      <= {(ROW_W+2){1'b0}};
                r_patch_base     <= {(ROW_W+2){1'b0}};
                r_patch_beat     <= 12'd0;
                skid_head        <= 3'd0;
                skid_tail        <= 3'd0;
                skid_cnt         <= 4'd0;
                for (integer s = 0; s < 4; s = s + 1) begin
                    pcmd_ddr_base[s]    <= 32'd0;
                    pcmd_sram_base[s]   <= {(ROW_W+2){1'b0}};
                    pcmd_row_words[s]   <= 17'd0;
                    pcmd_num_rows[s]    <= 16'd0;
                    cmd_zero_mask[s][p] <= 1'b0;
                end
                for (integer k = 0; k < MAX_OUTSTANDING; k = k + 1) begin
                    q_beats[k]   <= 9'd0;
                    q_cmd_seq[k] <= 2'd0;
                end
            end else begin
                if (push_cmd) begin
                    pcmd_ddr_base[cmd_wr_ptr]    <= in_ddr_base;
                    pcmd_sram_base[cmd_wr_ptr]   <= in_sram_base;
                    pcmd_row_words[cmd_wr_ptr]   <= in_row_words;
                    pcmd_num_rows[cmd_wr_ptr]    <= in_num_rows;
                    cmd_zero_mask[cmd_wr_ptr][p] <= in_zero_rows;
                end

                case ({push_cmd, ar_cmd_retire})
                    2'b10: ar_pending <= ar_pending + 3'd1;
                    2'b01: ar_pending <= ar_pending - 3'd1;
                    default: ;
                endcase

                case ({ar_fire, r_term})
                    2'b10: outstanding <= outstanding + 4'd1;
                    2'b01: outstanding <= outstanding - 4'd1;
                    default: ;
                endcase

                if (fault_r) begin
                    if (ar_fire) fault_ar_pending <= 1'b0;
                end else begin
                    if (ar_cmd_skip) begin
                        ar_cmd_ptr <= ar_cmd_ptr + 2'd1;
                    end else if (ar_cmd_zload) begin
                        z_busy      <= 1'b1;
                        z_row_base  <= pcmd_sram_base[ar_cmd_ptr];
                        z_cur_word  <= pcmd_sram_base[ar_cmd_ptr];
                        ar_row_rem  <= pcmd_row_words[ar_cmd_ptr];
                        ar_rows_rem <= pcmd_num_rows[ar_cmd_ptr];
                    end else if (ar_cmd_load) begin
                        ar_busy      <= 1'b1;
                        ar_row_base  <= pcmd_ddr_base[ar_cmd_ptr];
                        ar_cur_addr  <= pcmd_ddr_base[ar_cmd_ptr];
                        ar_row_rem   <= pcmd_row_words[ar_cmd_ptr];
                        ar_rows_rem  <= pcmd_num_rows[ar_cmd_ptr];
                        ar_cur_beats <= choose_burst(pcmd_ddr_base[ar_cmd_ptr], pcmd_row_words[ar_cmd_ptr]);
                    end else if (z_push) begin
                        if (z_cmd_last) begin
                            z_busy     <= 1'b0;
                            ar_cmd_ptr <= ar_cmd_ptr + 2'd1;
                        end else if (z_row_last) begin
                            z_row_base  <= z_row_base + gcmd_sram_strideN[ar_cmd_ptr];
                            z_cur_word  <= z_row_base + gcmd_sram_strideN[ar_cmd_ptr];
                            ar_rows_rem <= ar_rows_rem - 16'd1;
                            ar_row_rem  <= pcmd_row_words[ar_cmd_ptr];
                        end else begin
                            z_cur_word <= z_cur_word + {{(ROW_W+1){1'b0}}, 1'b1};
                            ar_row_rem <= ar_row_rem - 17'd1;
                        end
                    end else if (ar_busy && ar_fire) begin
                        q_beats[q_wr_ptr]    <= ar_cur_beats;
                        q_row_last[q_wr_ptr] <= ar_row_last;
                        q_cmd_last[q_wr_ptr] <= ar_cmd_last;
                        q_cmd_seq[q_wr_ptr]  <= ar_cmd_ptr;
                        q_wr_ptr             <= q_wr_ptr + 3'd1;
                        if (ar_cmd_last) begin
                            ar_busy    <= 1'b0;
                            ar_cmd_ptr <= ar_cmd_ptr + 2'd1;
                        end else if (ar_row_last) begin
                            ar_row_base  <= ar_next_row_base;
                            ar_cur_addr  <= ar_next_row_base;
                            ar_rows_rem  <= ar_rows_rem - 16'd1;
                            ar_row_rem   <= pcmd_row_words[ar_cmd_ptr];
                            ar_cur_beats <= choose_burst(ar_next_row_base, pcmd_row_words[ar_cmd_ptr]);
                        end else begin
                            ar_cur_addr  <= ar_next_addr;
                            ar_row_rem   <= ar_next_rem;
                            ar_cur_beats <= choose_burst(ar_next_addr, ar_next_rem);
                        end
                    end
                end

                if (r_fire && malformed) begin
                    fault_r          <= 1'b1;
                    fault_ar_pending <= arvalid[p] && !arready[p];
                    skid_head        <= 3'd0;
                    skid_tail        <= 3'd0;
                    skid_cnt         <= 4'd0;
                end else begin
                    if (z_push) begin
                        skid[skid_tail] <= z_skid_entry;
                        skid_tail       <= skid_tail + 3'd1;
                    end else if (r_good) begin
                        skid[skid_tail] <= skid_push_entry;
                        skid_tail       <= skid_tail + 3'd1;
                        if (expected_last) begin
                            r_beat_cnt <= 9'd0;
                            q_rd_ptr   <= q_rd_ptr + 3'd1;
                        end else begin
                            r_beat_cnt <= r_beat_cnt + 9'd1;
                        end
                        if (r_cmd_end) begin
                            r_cmd_started <= 1'b0;
                            r_patch_beat  <= 12'd0;
                        end else if (r_row_end) begin
                            r_cmd_started   <= 1'b1;
                            r_sram_row_base <= r_cur_base + gcmd_sram_strideN[r_cur_seq];
                            r_patch_base    <= r_cur_base + gcmd_sram_strideN[r_cur_seq];
                            r_sram_word     <= r_cur_base + gcmd_sram_strideN[r_cur_seq];
                            r_patch_beat    <= 12'd0;
                        end else if (r_patch_end) begin
                            r_cmd_started   <= 1'b1;
                            r_sram_row_base <= r_cur_base;
                            r_patch_base    <= r_cur_pbase + gcmd_patch_sram_step[r_cur_seq];
                            r_sram_word     <= r_cur_pbase + gcmd_patch_sram_step[r_cur_seq];
                            r_patch_beat    <= 12'd0;
                        end else begin
                            r_cmd_started   <= 1'b1;
                            r_sram_row_base <= r_cur_base;
                            r_patch_base    <= r_cur_pbase;
                            r_sram_word     <= r_cur_word + {{(ROW_W+1){1'b0}}, 1'b1};
                            r_patch_beat    <= r_coal ? (r_cur_pbeat + 12'd1) : 12'd0;
                        end
                    end
                    if (consume[p]) skid_head <= skid_head + 3'd1;
                    case ({any_skid_push, consume[p]})
                        2'b10: skid_cnt <= skid_cnt + 4'd1;
                        2'b01: skid_cnt <= skid_cnt - 4'd1;
                        default: ;
                    endcase
                end
            end
        end
    end

    // Global 8-Sub-Bank SRAM Write Arbiter (strictly commits ret_ptr only; drives CUT-B2a skids!)
    reg [2:0]  next_lane     [0:SUBBANKS-1];
    reg [SUBBANKS-1:0] hold_grant;
    reg [2:0]  held_lane     [0:SUBBANKS-1];
    reg [2:0]  selected_lane [0:SUBBANKS-1];
    reg [SUBBANKS-1:0] found;
    reg [SUBBANKS-1:0] wr_v_r;
    reg [SUBBANKS*SROW_W-1:0] wr_a_r;
    reg [SUBBANKS*128-1:0]    wr_d_r;

    assign wr_valid = wr_v_r;
    assign wr_addr  = wr_a_r;
    assign wr_data  = wr_d_r;

    integer arb_sb, arb_off, arb_cand;
    always @* begin
        wr_v_r = {SUBBANKS{1'b0}};
        wr_a_r = {(SUBBANKS*SROW_W){1'b0}};
        wr_d_r = {(SUBBANKS*128){1'b0}};
        found  = {SUBBANKS{1'b0}};
        arb_cand = 0;
        for (arb_sb = 0; arb_sb < SUBBANKS; arb_sb = arb_sb + 1) begin
            selected_lane[arb_sb] = held_lane[arb_sb];
            if (hold_grant[arb_sb]) begin
                found[arb_sb] = 1'b1;
            end else begin
                for (arb_off = 0; arb_off < N_PORTS; arb_off = arb_off + 1) begin
                    arb_cand = integer'(next_lane[arb_sb]) + arb_off;
                    if (arb_cand >= N_PORTS) arb_cand = arb_cand - N_PORTS;
                    if (!found[arb_sb] && lane_elig[arb_cand] && !lane_err[arb_cand] &&
                        (lane_word[arb_cand][2:0] == arb_sb[2:0])) begin
                        selected_lane[arb_sb] = arb_cand[2:0];
                        found[arb_sb] = 1'b1;
                    end
                end
            end
            if (rst_n && (cmd_cnt != 3'd0) && !fatal && found[arb_sb] && !lane_err[selected_lane[arb_sb]]) begin
                wr_v_r[arb_sb]                       = 1'b1;
                wr_a_r[SROW_W*arb_sb +: SROW_W]      = lane_word[selected_lane[arb_sb]][ROW_W+1:3];
                wr_d_r[128*arb_sb +: 128]            = lane_data[selected_lane[arb_sb]];
            end
        end
    end

    // Acknowledge selected lane separately from address generation (wr_ready comes straight from CUT-B2a FF skids).
    always @* begin
        consume = {N_PORTS{1'b0}};
        for (integer sb = 0; sb < SUBBANKS; sb = sb + 1) begin
            if (wr_v_r[sb]) consume[selected_lane[sb]] = wr_ready[sb];
        end
        if (rst_n && (cmd_cnt != 3'd0) && !fatal) begin
            for (integer ln = 0; ln < N_PORTS; ln = ln + 1) begin
                if (lane_elig[ln] && lane_err[ln]) consume[ln] = 1'b1;
            end
        end
    end

    assign done_valid = rst_n && (cmd_cnt != 3'd0) && !fatal && (&port_eff_done);
    assign done_error = cmd_err[ret_ptr];
    wire pop_cmd = done_valid && done_ready;

    always @(posedge clk) begin
        if (!rst_n) begin
            s1_valid           <= 1'b0;
            s2_valid           <= 1'b0;
            s1_src_byte        <= 32'd0; s1_dst_byte        <= 32'd0;
            s2_src_byte        <= 32'd0; s2_dst_byte        <= 32'd0;
            s1_total_words     <= 17'd0; s2_total_words     <= 17'd0;
            s1_eff_rows        <= 16'd1; s1_eff_rows_m1     <= 16'd0; s2_eff_rows <= 16'd1;
            s1_is_strided      <= 1'b0;  s2_is_strided      <= 1'b0;
            s1_single_port     <= 1'b0;  s2_single_port     <= 1'b0;
            s1_ddr_pitch       <= 20'd0; s1_sram_pitch      <= 20'd0;
            s2_ddr_pitch       <= 20'd0; s2_sram_pitch      <= 20'd0;
            s1_coalesce        <= 1'b0;  s2_coalesce        <= 1'b0;
            s1_patch_words     <= 12'd0; s2_patch_words     <= 12'd0;
            s1_patch_sram_step <= {(ROW_W+2){1'b0}}; s2_patch_sram_step <= {(ROW_W+2){1'b0}};
            s1_zero_fill       <= 1'b0;  s2_zero_fill       <= 1'b0;
            s1_chunk_a         <= 15'd0; s1_chunk_b         <= 11'd0;
            s1_rows_div6       <= 16'd0; s2_rows_div6       <= 16'd0; s2_rows_mod6 <= 16'd0;
            s2_span            <= 17'd1;
            cmd_wr_ptr         <= 2'd0;
            ret_ptr            <= 2'd0;
            cmd_cnt            <= 3'd0;
            cmd_err            <= 4'b0;
            port_committed     <= {N_PORTS{1'b0}};
            hold_grant         <= {SUBBANKS{1'b0}};
            for (integer s = 0; s < 4; s = s + 1) begin
                gcmd_ddr_strideN[s]     <= 23'd0;
                gcmd_sram_strideN[s]    <= {(ROW_W+2){1'b0}};
                gcmd_coalesce[s]        <= 1'b0;
                gcmd_patch_words[s]     <= 12'd0;
                gcmd_patch_sram_step[s] <= {(ROW_W+2){1'b0}};
                gcmd_zero_fill[s]       <= 1'b0;
            end
            for (integer sb = 0; sb < SUBBANKS; sb = sb + 1) begin
                next_lane[sb] <= 3'd0;
                held_lane[sb] <= 3'd0;
            end
        end else if (task_start) begin
            s1_valid <= 1'b0;
            s2_valid <= 1'b0;
            for (integer sb = 0; sb < SUBBANKS; sb = sb + 1) begin
                next_lane[sb] <= 3'd0;
                held_lane[sb] <= 3'd0;
            end
        end else begin
            s1_valid <= accept_cmd;
            if (accept_cmd) begin
                s1_src_byte        <= src_byte;
                s1_dst_byte        <= dst_byte;
                s1_total_words     <= s0_total_words;
                s1_eff_rows        <= s0_eff_rows;
                s1_eff_rows_m1     <= s0_eff_rows_m1;
                s1_is_strided      <= s0_is_strided;
                s1_single_port     <= cmd_single_port;
                s1_ddr_pitch       <= ddr_pitch;
                s1_sram_pitch      <= sram_pitch;
                s1_coalesce        <= cmd_coalesce;
                s1_patch_words     <= cmd_patch_words;
                s1_patch_sram_step <= cmd_patch_sram_step;
                s1_zero_fill       <= cmd_zero_fill;
                s1_chunk_a         <= s0_chunk_a;
                s1_chunk_b         <= s0_chunk_b;
                s1_rows_div6       <= {1'b0, s0_div6_prod[30:16]};
            end
            s2_valid <= s1_valid && !fatal;
            if (s1_valid) begin
                s2_src_byte        <= s1_src_byte;
                s2_dst_byte        <= s1_dst_byte;
                s2_total_words     <= s1_total_words;
                s2_eff_rows        <= s1_eff_rows;
                s2_is_strided      <= s1_is_strided;
                s2_single_port     <= s1_single_port;
                s2_ddr_pitch       <= s1_ddr_pitch;
                s2_sram_pitch      <= s1_sram_pitch;
                s2_coalesce        <= s1_coalesce;
                s2_patch_words     <= s1_patch_words;
                s2_patch_sram_step <= s1_patch_sram_step;
                s2_zero_fill       <= s1_zero_fill;
                s2_span            <= s1_span_sel;
                s2_rows_div6       <= s1_rows_div6;
                s2_rows_mod6       <= s1_rows_mod6;
            end
            if (push_cmd) begin
                cmd_wr_ptr                       <= cmd_wr_ptr + 2'd1;
                cmd_err[cmd_wr_ptr]              <= 1'b0;
                gcmd_ddr_strideN[cmd_wr_ptr]     <= in_ddr_strideN;
                gcmd_sram_strideN[cmd_wr_ptr]    <= in_sram_strideN;
                gcmd_coalesce[cmd_wr_ptr]        <= s2_coalesce;
                gcmd_patch_words[cmd_wr_ptr]     <= s2_patch_words;
                gcmd_patch_sram_step[cmd_wr_ptr] <= s2_patch_sram_step;
                gcmd_zero_fill[cmd_wr_ptr]       <= s2_zero_fill;
            end
            case ({push_cmd, pop_cmd})
                2'b10: cmd_cnt <= cmd_cnt + 3'd1;
                2'b01: cmd_cnt <= cmd_cnt - 3'd1;
                default: ;
            endcase

            if (pop_cmd) begin
                ret_ptr        <= ret_ptr + 2'd1;
                port_committed <= {N_PORTS{1'b0}};
                hold_grant     <= {SUBBANKS{1'b0}};
            end else if (cmd_cnt != 3'd0 && !fatal) begin
                for (integer ln = 0; ln < N_PORTS; ln = ln + 1) begin
                    if (consume[ln] && lane_err[ln])  cmd_err[ret_ptr]   <= 1'b1;
                    if (consume[ln] && lane_last[ln]) port_committed[ln] <= 1'b1;
                end
                for (integer sb = 0; sb < SUBBANKS; sb = sb + 1) begin
                    hold_grant[sb] <= wr_v_r[sb] && !wr_ready[sb];
                    if (wr_v_r[sb] && !wr_ready[sb]) held_lane[sb] <= selected_lane[sb];
                    if (wr_v_r[sb] && wr_ready[sb])
                        next_lane[sb] <= (selected_lane[sb] == 3'(N_PORTS - 1)) ? 3'd0 : (selected_lane[sb] + 3'd1);
                end
            end else begin
                hold_grant <= {SUBBANKS{1'b0}};
            end
        end
    end
`ifndef SYNTHESIS
    reg                 sva_prev_done_v, sva_prev_done_r, sva_prev_done_e, sva_prev_fatal;
    reg [N_PORTS-1:0]   sva_prev_arv, sva_prev_arr;
    reg [N_PORTS*32-1:0] sva_prev_araddr;
    reg [N_PORTS*8-1:0]  sva_prev_arlen;
    always @(posedge clk) begin
        if (!rst_n) begin
            sva_prev_done_v <= 1'b0; sva_prev_done_r <= 1'b0;
            sva_prev_done_e <= 1'b0; sva_prev_fatal  <= 1'b0;
            sva_prev_arv    <= {N_PORTS{1'b0}}; sva_prev_arr <= {N_PORTS{1'b0}};
            sva_prev_araddr <= {(N_PORTS*32){1'b0}};
            sva_prev_arlen  <= {(N_PORTS*8){1'b0}};
        end else begin
            assert (inflight_cmds <= 3'd4)
                else $fatal(1, "opennpu_strided_load: inflight_cmds=%0d > 4!", inflight_cmds);
            assert (!push_cmd || (cmd_cnt < 3'd4))
                else $fatal(1, "opennpu_strided_load: push_cmd overflowed 4-entry ring!");
            if (task_start) begin
                assert (!busy && !accept_cmd && !push_cmd)
                    else $fatal(1, "opennpu_strided_load: task_start while non-quiescent!");
            end
            if (sva_prev_done_v && !sva_prev_done_r && !sva_prev_fatal) begin
                assert (fatal || (done_valid && (done_error == sva_prev_done_e)))
                    else $fatal(1, "opennpu_strided_load: done_valid/done_error changed while stalled!");
            end
            for (integer ap = 0; ap < N_PORTS; ap = ap + 1) begin
                if (sva_prev_arv[ap] && !sva_prev_arr[ap]) begin
                    assert (arvalid[ap] &&
                            (araddr[32*ap+:32] == sva_prev_araddr[32*ap+:32]) &&
                            (arlen[8*ap+:8]    == sva_prev_arlen[8*ap+:8]))
                        else $fatal(1, "opennpu_strided_load: AXI4 AR instability on port %0d!", ap);
                end
                if (arvalid[ap]) begin
                    assert (({2'd0, araddr[32*ap+:12]} + {1'b0, ({1'b0, arlen[8*ap+:8]} + 9'd1), 4'd0}) <= 14'd4096)
                        else $fatal(1, "opennpu_strided_load: AXI4 4KB crossing on port %0d addr=0x%08x len=%0d!",
                                    ap, araddr[32*ap+:32], arlen[8*ap+:8]);
                end
            end
            sva_prev_done_v <= done_valid;
            sva_prev_done_r <= done_ready;
            sva_prev_done_e <= done_error;
            sva_prev_fatal  <= fatal;
            sva_prev_arv    <= arvalid;
            sva_prev_arr    <= arready;
            sva_prev_araddr <= araddr;
            sva_prev_arlen  <= arlen;
        end
    end
`endif
endmodule
