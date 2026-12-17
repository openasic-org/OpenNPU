`timescale 1ns/1ps
module opennpu_strided_store #(
    parameter integer BANKS = 4,
    parameter integer DEPTH = 10240,
    parameter integer MAX_BURST_BEATS = 16,
    parameter integer MAX_OUTSTANDING = 8,
    localparam integer ROW_W = $clog2(DEPTH)
) (
    input  wire                   clk,
    input  wire                   rst_n,
    input  wire                   task_start,
    input  wire                   cmd_valid,
    output wire                   cmd_ready,
    input  wire [31:0]            src_byte,
    input  wire [31:0]            dst_byte,
    input  wire [31:0]            byte_count,
    input  wire [15:0]            cmd_rows,
    input  wire [19:0]            ddr_pitch,
    input  wire [19:0]            sram_pitch,
    output wire                   done_valid,
    input  wire                   done_ready,
    output wire                   done_error,
    output wire                   busy,
    output wire [BANKS-1:0]       rd_valid,
    input  wire [BANKS-1:0]       rd_ready,
    output wire [BANKS*ROW_W-1:0] rd_row,
    input  wire [BANKS-1:0]       rsp_valid,
    output wire [BANKS-1:0]       rsp_ready,
    input  wire [BANKS*128-1:0]   rsp_data,
    output wire [127:0]           awaddr,
    output wire [31:0]            awlen,
    output wire [3:0]             awvalid,
    input  wire [3:0]             awready,
    output wire [511:0]           wdata,
    output wire [63:0]            wstrb,
    output wire [3:0]             wlast,
    output wire [3:0]             wvalid,
    input  wire [3:0]             wready,
    input  wire [7:0]             bresp,
    input  wire [15:0]            bid,
    input  wire [3:0]             bvalid,
    output wire [3:0]             bready
);
    // Global 4-deep command retirement ring
    reg [1:0] cmd_wr_ptr, ret_ptr;
    reg [2:0] cmd_cnt;
    reg [3:0] cmd_zero_mask [0:3];
    reg [3:0] port_done_cmd [0:3];
    reg [3:0] cmd_err;
    reg       fatal_bid_err;

    assign busy      = (cmd_cnt != 3'd0);
    assign cmd_ready = rst_n && !task_start && !fatal_bid_err && (cmd_cnt < 3'd4);

    wire push_cmd = cmd_valid && cmd_ready;

    wire [15:0] eff_rows    = (cmd_rows == 16'd0) ? 16'd1 : cmd_rows;
    wire        is_strided  = (eff_rows > 16'd1);
    wire [31:0] total_words = byte_count >> 4;
    wire [31:0] span        = {2'b0, total_words[31:4], 2'b01};

    function automatic [8:0] choose_burst(input [31:0] addr, input [27:0] count);
        reg [27:0] chosen;
        reg [12:0] bytes_to_boundary;
        begin
            bytes_to_boundary = 13'd4096 - {1'b0, addr[11:0]};
            chosen = count;
            if (chosen > 28'(MAX_BURST_BEATS)) chosen = 28'(MAX_BURST_BEATS);
            if (chosen > {19'd0, bytes_to_boundary[12:4]}) chosen = {19'd0, bytes_to_boundary[12:4]};
            choose_burst = chosen[8:0];
        end
    endfunction

    // Inter-module wires between per-port controllers and global 4-bank SRAM arbiter/router
    wire [3:0]         port_has_work;
    wire [3:0]         port_rd_req;
    wire [1:0]         port_rd_bank [0:3];
    wire [ROW_W-1:0]   port_rd_row  [0:3];
    wire [2:0]         port_rd_slot [0:3];
    reg  [3:0]         port_rd_grant;

    reg  [3:0]         port_rsp_wr;
    reg  [2:0]         port_rsp_slot [0:3];
    reg  [127:0]       port_rsp_data [0:3];

    wire [3:0]         port_b_done_fire;
    wire [1:0]         port_b_done_gseq [0:3];
    wire [3:0]         port_b_err_fire;
    wire [3:0]         port_b_bid_err;
    wire [1:0]         port_b_err_gseq  [0:3];

    // -------------------------------------------------------------------------
    // Global 4-Bank SRAM Read Arbiter + 32-deep Distributed-RAM Bank Owner Queues
    // -------------------------------------------------------------------------
    reg [1:0] rd_rr, rsp_rr;
    reg [BANKS-1:0]       rd_valid_comb;
    reg [BANKS*ROW_W-1:0] rd_row_comb;
    reg [1:0]             bank_win_p [0:3];

    // 32-deep x 5-bit {port[1:0], slot[2:0]} queue per SRAM bank (0 BRAM36, never overflows)
    (* ram_style="distributed" *) reg [4:0] boq_mem [0:3][0:31];
    reg [4:0] boq_head [0:3], boq_tail [0:3];
    reg [5:0] boq_cnt  [0:3];

    wire [3:0] boq_valid;
    wire [1:0] boq_head_port [0:3];
    wire [2:0] boq_head_slot [0:3];
    for (genvar b = 0; b < 4; b = b + 1) begin : boq_peek
        assign boq_valid[b]     = (boq_cnt[b] != 6'd0);
        assign boq_head_port[b] = boq_mem[b][boq_head[b]][4:3];
        assign boq_head_slot[b] = boq_mem[b][boq_head[b]][2:0];
    end

    always @* begin
        rd_valid_comb = 4'd0;
        rd_row_comb   = {(BANKS*ROW_W){1'b0}};
        for (integer b = 0; b < 4; b = b + 1) begin
            bank_win_p[b] = 2'd0;
            for (integer k = 0; k < 4; k = k + 1) begin
                integer p;
                p = (integer'(rd_rr) + k) & 3;
                if (boq_cnt[b] < 6'd32 && !rd_valid_comb[b] && port_rd_req[p] &&
                    (port_rd_bank[p] == b[1:0])) begin
                    rd_valid_comb[b]            = 1'b1;
                    rd_row_comb[b*ROW_W+:ROW_W] = port_rd_row[p];
                    bank_win_p[b]               = p[1:0];
                end
            end
        end
    end
    // Grants consume ready. The chosen row and request do not depend on it.
    always @* begin
        port_rd_grant = 4'd0;
        for (integer b = 0; b < 4; b = b + 1)
            if (rd_valid_comb[b] && rd_ready[b])
                port_rd_grant[bank_win_p[b]] = 1'b1;
    end
    assign rd_valid = rst_n ? rd_valid_comb : 4'd0;
    assign rd_row   = rd_row_comb;

    // Arbitrates each port p purely from registered (boq_valid, boq_head_port, rsp_rr); port_rsp_wr & boq pop
    // remain strictly gated by (rsp_valid[b] && rsp_ready[b]); rsp_rr rotates whenever |boq_valid so no bank starves.
    reg [3:0] rsp_ready_comb;
    reg [3:0] port_rsp_grant;
    always @* begin
        rsp_ready_comb = 4'd0;
        port_rsp_grant = 4'd0;
        port_rsp_wr    = 4'd0;
        for (integer p = 0; p < 4; p = p + 1) begin
            port_rsp_slot[p] = 3'd0;
            port_rsp_data[p] = 128'd0;
            for (integer k = 0; k < 4; k = k + 1) begin
                integer b;
                b = (integer'(rsp_rr) + k) & 3;
                if (!port_rsp_grant[p] && boq_valid[b] && (boq_head_port[b] == p[1:0])) begin
                    port_rsp_grant[p] = 1'b1;
                    rsp_ready_comb[b] = 1'b1;
                    port_rsp_wr[p]    = rst_n && rsp_valid[b];
                    port_rsp_slot[p]  = boq_head_slot[b];
                    port_rsp_data[p]  = rsp_data[b*128 +: 128];
                end
            end
        end
    end
    assign rsp_ready = rst_n ? rsp_ready_comb : 4'd0;

    always @(posedge clk) begin
        if (!rst_n) begin
            rd_rr  <= 2'd0;
            rsp_rr <= 2'd0;
            for (integer b = 0; b < 4; b = b + 1) begin
                boq_head[b] <= 5'd0;
                boq_tail[b] <= 5'd0;
                boq_cnt[b]  <= 6'd0;
            end
        end else if (task_start) begin
            rd_rr  <= 2'd0;
            rsp_rr <= 2'd0;
        end else begin
            if (|(rd_valid & rd_ready)) rd_rr  <= rd_rr  + 2'd1;
            if (|boq_valid)             rsp_rr <= rsp_rr + 2'd1;
            for (integer b = 0; b < 4; b = b + 1) begin
                logic push_b, pop_b;
                push_b = rd_valid[b] && rd_ready[b];
                pop_b  = rsp_valid[b] && rsp_ready[b];
                if (push_b) begin
                    boq_mem[b][boq_tail[b]] <= {bank_win_p[b], port_rd_slot[bank_win_p[b]]};
                    boq_tail[b]             <= boq_tail[b] + 5'd1;
                end
                if (pop_b) begin
                    boq_head[b] <= boq_head[b] + 5'd1;
                end
                case ({push_b, pop_b})
                    2'b10: boq_cnt[b] <= boq_cnt[b] + 6'd1;
                    2'b01: boq_cnt[b] <= boq_cnt[b] - 6'd1;
                    default: ;
                endcase
            end
        end
    end

    // -------------------------------------------------------------------------
    // 4 Independent HP0..HP3 Multi-Outstanding Strided Write Ports
    // -------------------------------------------------------------------------
    for (genvar p = 0; p < 4; p = p + 1) begin : port
        // Precompute port p's geometry for incoming push_cmd
        wire [31:0] first_bal = span * p;
        wire [31:0] first_w   = (total_words < 32'd4) ?
                                ((total_words <= 32'(p)) ? total_words : 32'(p)) : first_bal;
        wire [31:0] stop_w    = (p == 3) ? total_words :
                                ((total_words < 32'd4) ?
                                 ((total_words < 32'(p + 1)) ? total_words : 32'(p + 1)) :
                                 (first_bal + span));

        wire        str_has_row   = (eff_rows > 16'(p));
        wire [15:0] str_num_rows  = str_has_row ? (((eff_rows - 16'd1 - 16'(p)) >> 2) + 16'd1) : 16'd0;
        wire [31:0] str_ddr_off   = (p == 0) ? 32'd0 :
                                    (p == 1) ? {12'd0, ddr_pitch} :
                                    (p == 2) ? {11'd0, ddr_pitch, 1'b0} :
                                               ({11'd0, ddr_pitch, 1'b0} + {12'd0, ddr_pitch});
        wire [ROW_W+1:0] sp_w     = (ROW_W+2)'(sram_pitch >> 4);
        wire [ROW_W+1:0] str_sram_off = (p == 0) ? {(ROW_W+2){1'b0}} :
                                        (p == 1) ? sp_w :
                                        (p == 2) ? (sp_w << 1) : ((sp_w << 1) + sp_w);

        wire [27:0]      in_row_words = is_strided ? total_words[27:0] : (stop_w[27:0] - first_w[27:0]);
        wire [15:0]      in_num_rows  = is_strided ? str_num_rows : ((stop_w > first_w) ? 16'd1 : 16'd0);
        wire [31:0]      in_ddr_base  = is_strided ? (dst_byte + str_ddr_off) : (dst_byte + (first_w << 4));
        wire [ROW_W+1:0] in_sram_base = is_strided ? ((ROW_W+2)'(src_byte >> 4) + str_sram_off) :
                                                     ((ROW_W+2)'(src_byte >> 4) + first_w[ROW_W+1:0]);
        wire [21:0]      in_ddr_s4    = {ddr_pitch, 2'b00};
        wire [ROW_W+1:0] in_sram_s4   = (sp_w << 2);

        assign port_has_work[p] = (in_num_rows != 16'd0) && (in_row_words != 28'd0);

        // Per-port 4-entry command descriptor FIFO (shared by independent SRAM-read & AXI-AW cursors)
        reg [1:0]        pcmd_gseq         [0:3];
        reg [31:0]       pcmd_ddr_base     [0:3];
        reg [ROW_W+1:0]  pcmd_sram_base    [0:3];
        reg [27:0]       pcmd_row_words    [0:3];
        reg [15:0]       pcmd_num_rows     [0:3];
        reg [21:0]       pcmd_ddr_stride4  [0:3];
        reg [ROW_W+1:0]  pcmd_sram_stride4 [0:3];

        reg [1:0] p_wr;
        wire      p_push = push_cmd && port_has_work[p];

        // --- Cursor 1: SRAM Read Engine + 8-slot direct-indexed W-buffer ---
        reg [1:0]       rd_q_head;
        reg [2:0]       rd_q_cnt;
        reg             rd_active;
        reg [ROW_W+1:0] rd_row_base, rd_cur_word, rd_sram_s4;
        reg [27:0]      rd_row_words_cfg, rd_words_rem;
        reg [15:0]      rd_rows_rem;

        (* ram_style="distributed" *) reg [127:0] wbuf [0:7];
        reg [7:0] wbuf_valid;
        reg [3:0] rd_alloc_ptr, w_pop_ptr;
        wire [3:0] slots_used = rd_alloc_ptr - w_pop_ptr;

        assign port_rd_req[p]  = rst_n && rd_active && (slots_used < 4'd8);
        assign port_rd_bank[p] = rd_cur_word[1:0];
        assign port_rd_row[p]  = rd_cur_word[ROW_W+1:2];
        assign port_rd_slot[p] = rd_alloc_ptr[2:0];

        wire rd_done_word = port_rd_grant[p] && (rd_words_rem == 28'd1);
        wire rd_done_cmd  = rd_done_word && (rd_rows_rem == 16'd1);
        wire rd_can_start = (!rd_active || rd_done_cmd) && ((rd_q_cnt != 3'd0) || p_push);

        // --- Cursor 2: AXI AW Burst Issuer ---
        reg [1:0]  aw_q_head;
        reg [2:0]  aw_q_cnt;
        reg        aw_active;
        reg [1:0]  aw_gseq;
        reg [31:0] aw_row_base, aw_cur_addr;
        reg [21:0] aw_ddr_s4;
        reg [27:0] aw_row_words_cfg, aw_words_rem;
        reg [15:0] aw_rows_rem;
        reg [8:0]  aw_cur_beats;

        // Per-port 8-deep W-burst length queue & B-response metadata queue
        reg [8:0] w_bq [0:7];
        reg [2:0] w_bhead, w_btail;
        reg [3:0] w_bq_cnt;
        reg [8:0] w_beat_cnt;

        reg [1:0] b_gseq_q [0:7];
        reg [7:0] b_last_q;
        reg [2:0] b_head, b_tail;
        reg [3:0] b_cnt;

        assign awaddr[32*p+:32] = aw_cur_addr;
        assign awlen[8*p+:8]    = aw_cur_beats[7:0] - 8'd1;
        assign awvalid[p]       = rst_n && aw_active && (w_bq_cnt < 4'd8) && (b_cnt < 4'(MAX_OUTSTANDING));
        wire aw_fire            = awvalid[p] && awready[p];

        wire [27:0] aw_rem_after = aw_words_rem - {19'd0, aw_cur_beats};
        wire [31:0] aw_addr_next = aw_cur_addr + ({23'd0, aw_cur_beats} << 4);
        wire [31:0] aw_next_rbase = aw_row_base + {10'd0, aw_ddr_s4};
        wire        aw_done_cmd  = aw_fire && (aw_rem_after == 28'd0) && (aw_rows_rem == 16'd1);
        wire        aw_can_start = (!aw_active || aw_done_cmd) && ((aw_q_cnt != 3'd0) || p_push);

        // W channel
        assign wvalid[p]         = rst_n && (w_bq_cnt != 4'd0) && wbuf_valid[w_pop_ptr[2:0]];
        assign wdata[128*p+:128] = wbuf[w_pop_ptr[2:0]];
        assign wstrb[16*p+:16]   = 16'hffff;
        assign wlast[p]          = (w_beat_cnt == (w_bq[w_bhead] - 9'd1));
        wire w_fire              = wvalid[p] && wready[p];
        wire w_burst_done        = w_fire && wlast[p];

        // B channel (D3 P1 fix: verify expected BID==0 in addition to BRESP==OKAY!)
        assign bready[p]           = rst_n && (b_cnt != 4'd0);
        wire b_fire                = bvalid[p] && bready[p];
        wire b_bad_id              = b_fire && (bid[4*p+:4] != 4'd0);
        assign port_b_done_fire[p] = b_fire && b_last_q[b_head];
        assign port_b_done_gseq[p] = b_gseq_q[b_head];
        assign port_b_err_fire[p]  = b_fire && ((bresp[2*p+:2] != 2'b00) || (bid[4*p+:4] != 4'd0));
        assign port_b_bid_err[p]   = b_bad_id;
        assign port_b_err_gseq[p]  = b_gseq_q[b_head];

        always @(posedge clk) begin
            if (!rst_n) begin
                p_wr <= 2'd0;
                rd_q_head <= 2'd0; rd_q_cnt <= 3'd0; rd_active <= 1'b0;
                rd_row_base <= 0; rd_cur_word <= 0; rd_sram_s4 <= 0;
                rd_row_words_cfg <= 28'd0; rd_words_rem <= 28'd0; rd_rows_rem <= 16'd0;
                wbuf_valid <= 8'd0; rd_alloc_ptr <= 4'd0; w_pop_ptr <= 4'd0;
                aw_q_head <= 2'd0; aw_q_cnt <= 3'd0; aw_active <= 1'b0; aw_gseq <= 2'd0;
                aw_row_base <= 32'd0; aw_cur_addr <= 32'd0; aw_ddr_s4 <= 22'd0;
                aw_row_words_cfg <= 28'd0; aw_words_rem <= 28'd0; aw_rows_rem <= 16'd0; aw_cur_beats <= 9'd0;
                w_bhead <= 3'd0; w_btail <= 3'd0; w_bq_cnt <= 4'd0; w_beat_cnt <= 9'd0;
                b_head <= 3'd0; b_tail <= 3'd0; b_cnt <= 4'd0; b_last_q <= 8'd0;
                for (integer k = 0; k < 4; k = k + 1) begin
                    pcmd_gseq[k] <= 2'd0; pcmd_ddr_base[k] <= 32'd0; pcmd_sram_base[k] <= 0;
                    pcmd_row_words[k] <= 28'd0; pcmd_num_rows[k] <= 16'd0;
                    pcmd_ddr_stride4[k] <= 22'd0; pcmd_sram_stride4[k] <= 0;
                end
                for (integer k = 0; k < 8; k = k + 1) begin
                    w_bq[k] <= 9'd0; b_gseq_q[k] <= 2'd0;
                end
            end else begin
                // Enqueue descriptor when this port has work
                if (p_push) begin
                    pcmd_gseq[p_wr]         <= cmd_wr_ptr;
                    pcmd_ddr_base[p_wr]     <= in_ddr_base;
                    pcmd_sram_base[p_wr]    <= in_sram_base;
                    pcmd_row_words[p_wr]    <= in_row_words;
                    pcmd_num_rows[p_wr]     <= in_num_rows;
                    pcmd_ddr_stride4[p_wr]  <= in_ddr_s4;
                    pcmd_sram_stride4[p_wr] <= in_sram_s4;
                    p_wr                    <= p_wr + 2'd1;
                end

                // --- Cursor 1: SRAM Read FSM ---
                begin
                    logic rd_pop_q;
                    rd_pop_q = rd_can_start && (rd_q_cnt != 3'd0);
                    case ({p_push && !(rd_can_start && (rd_q_cnt == 3'd0)), rd_pop_q})
                        2'b10: rd_q_cnt <= rd_q_cnt + 3'd1;
                        2'b01: rd_q_cnt <= rd_q_cnt - 3'd1;
                        default: ;
                    endcase
                    if (rd_can_start) begin
                        rd_active <= 1'b1;
                        if (rd_q_cnt != 3'd0) begin
                            rd_row_base      <= pcmd_sram_base[rd_q_head];
                            rd_cur_word      <= pcmd_sram_base[rd_q_head];
                            rd_sram_s4       <= pcmd_sram_stride4[rd_q_head];
                            rd_row_words_cfg <= pcmd_row_words[rd_q_head];
                            rd_words_rem     <= pcmd_row_words[rd_q_head];
                            rd_rows_rem      <= pcmd_num_rows[rd_q_head];
                            rd_q_head        <= rd_q_head + 2'd1;
                        end else begin
                            // Direct bypass on empty queue
                            rd_row_base      <= in_sram_base;
                            rd_cur_word      <= in_sram_base;
                            rd_sram_s4       <= in_sram_s4;
                            rd_row_words_cfg <= in_row_words;
                            rd_words_rem     <= in_row_words;
                            rd_rows_rem      <= in_num_rows;
                            rd_q_head        <= rd_q_head + 2'd1;
                        end
                    end else if (rd_done_cmd) begin
                        rd_active <= 1'b0;
                    end else if (port_rd_grant[p]) begin
                        if (rd_done_word) begin
                            rd_row_base  <= rd_row_base + rd_sram_s4;
                            rd_cur_word  <= rd_row_base + rd_sram_s4;
                            rd_words_rem <= rd_row_words_cfg;
                            rd_rows_rem  <= rd_rows_rem - 16'd1;
                        end else begin
                            rd_cur_word  <= rd_cur_word + {{(ROW_W+1){1'b0}}, 1'b1};
                            rd_words_rem <= rd_words_rem - 28'd1;
                        end
                    end
                    if (port_rd_grant[p]) rd_alloc_ptr <= rd_alloc_ptr + 4'd1;
                end

                // --- W-buffer fill & drain (guaranteed disjoint slot indices) ---
                if (port_rsp_wr[p]) begin
                    wbuf[port_rsp_slot[p]]       <= port_rsp_data[p];
                    wbuf_valid[port_rsp_slot[p]] <= 1'b1;
                end
                if (w_fire) begin
                    wbuf_valid[w_pop_ptr[2:0]] <= 1'b0;
                    w_pop_ptr                  <= w_pop_ptr + 4'd1;
                    if (wlast[p]) begin
                        w_beat_cnt <= 9'd0;
                        w_bhead    <= w_bhead + 3'd1;
                    end else begin
                        w_beat_cnt <= w_beat_cnt + 9'd1;
                    end
                end

                // --- Cursor 2: AXI AW Burst FSM ---
                begin
                    logic aw_pop_q;
                    aw_pop_q = aw_can_start && (aw_q_cnt != 3'd0);
                    case ({p_push && !(aw_can_start && (aw_q_cnt == 3'd0)), aw_pop_q})
                        2'b10: aw_q_cnt <= aw_q_cnt + 3'd1;
                        2'b01: aw_q_cnt <= aw_q_cnt - 3'd1;
                        default: ;
                    endcase
                    if (aw_fire) begin
                        w_bq[w_btail]    <= aw_cur_beats;
                        w_btail          <= w_btail + 3'd1;
                        b_gseq_q[b_tail] <= aw_gseq;
                        b_last_q[b_tail] <= (aw_rem_after == 28'd0) && (aw_rows_rem == 16'd1);
                        b_tail           <= b_tail + 3'd1;
                    end
                    case ({aw_fire, w_burst_done})
                        2'b10: w_bq_cnt <= w_bq_cnt + 4'd1;
                        2'b01: w_bq_cnt <= w_bq_cnt - 4'd1;
                        default: ;
                    endcase
                    case ({aw_fire, b_fire})
                        2'b10: b_cnt <= b_cnt + 4'd1;
                        2'b01: b_cnt <= b_cnt - 4'd1;
                        default: ;
                    endcase
                    if (b_fire) b_head <= b_head + 3'd1;

                    if (aw_can_start) begin
                        aw_active <= 1'b1;
                        if (aw_q_cnt != 3'd0) begin
                            aw_gseq          <= pcmd_gseq[aw_q_head];
                            aw_row_base      <= pcmd_ddr_base[aw_q_head];
                            aw_cur_addr      <= pcmd_ddr_base[aw_q_head];
                            aw_ddr_s4        <= pcmd_ddr_stride4[aw_q_head];
                            aw_row_words_cfg <= pcmd_row_words[aw_q_head];
                            aw_words_rem     <= pcmd_row_words[aw_q_head];
                            aw_rows_rem      <= pcmd_num_rows[aw_q_head];
                            aw_cur_beats     <= choose_burst(pcmd_ddr_base[aw_q_head], pcmd_row_words[aw_q_head]);
                            aw_q_head        <= aw_q_head + 2'd1;
                        end else begin
                            aw_gseq          <= cmd_wr_ptr;
                            aw_row_base      <= in_ddr_base;
                            aw_cur_addr      <= in_ddr_base;
                            aw_ddr_s4        <= in_ddr_s4;
                            aw_row_words_cfg <= in_row_words;
                            aw_words_rem     <= in_row_words;
                            aw_rows_rem      <= in_num_rows;
                            aw_cur_beats     <= choose_burst(in_ddr_base, in_row_words);
                            aw_q_head        <= aw_q_head + 2'd1;
                        end
                    end else if (aw_done_cmd) begin
                        aw_active <= 1'b0;
                    end else if (aw_fire) begin
                        if (aw_rem_after != 28'd0) begin
                            aw_cur_addr  <= aw_addr_next;
                            aw_words_rem <= aw_rem_after;
                            aw_cur_beats <= choose_burst(aw_addr_next, aw_rem_after);
                        end else begin
                            aw_row_base  <= aw_next_rbase;
                            aw_cur_addr  <= aw_next_rbase;
                            aw_words_rem <= aw_row_words_cfg;
                            aw_rows_rem  <= aw_rows_rem - 16'd1;
                            aw_cur_beats <= choose_burst(aw_next_rbase, aw_row_words_cfg);
                        end
                    end
                end
            end
        end
    end

    // Global command retirement (strictly in command issue order once ALL 4 HP ports receive B)
    wire [3:0] ret_mask = port_done_cmd[ret_ptr] | cmd_zero_mask[ret_ptr];
    assign done_valid   = rst_n && (cmd_cnt != 3'd0) && (&ret_mask);
    assign done_error   = cmd_err[ret_ptr] || fatal_bid_err;
    wire   pop_cmd      = done_valid && done_ready;

    always @(posedge clk) begin
        if (!rst_n) begin
            cmd_wr_ptr <= 2'd0;
            ret_ptr    <= 2'd0;
            cmd_cnt    <= 3'd0;
            cmd_err    <= 4'd0;
            fatal_bid_err <= 1'b0;
            for (integer k = 0; k < 4; k = k + 1) begin
                cmd_zero_mask[k] <= 4'd0;
                port_done_cmd[k] <= 4'd0;
            end
        end else begin
            if (|port_b_bid_err) fatal_bid_err <= 1'b1;
            if (push_cmd) begin
                cmd_zero_mask[cmd_wr_ptr] <= ~port_has_work;
                port_done_cmd[cmd_wr_ptr] <= 4'd0;
                cmd_err[cmd_wr_ptr]       <= 1'b0;
                cmd_wr_ptr                <= cmd_wr_ptr + 2'd1;
            end
            for (integer p = 0; p < 4; p = p + 1) begin
                if (port_b_done_fire[p])
                    port_done_cmd[port_b_done_gseq[p]][p] <= 1'b1;
                if (port_b_err_fire[p])
                    cmd_err[port_b_err_gseq[p]] <= 1'b1;
            end
            if (pop_cmd) begin
                port_done_cmd[ret_ptr] <= 4'd0;
                cmd_err[ret_ptr]       <= 1'b0;
                ret_ptr                <= ret_ptr + 2'd1;
            end
            case ({push_cmd, pop_cmd})
                2'b10: cmd_cnt <= cmd_cnt + 3'd1;
                2'b01: cmd_cnt <= cmd_cnt - 3'd1;
                default: ;
            endcase
        end
    end
endmodule
