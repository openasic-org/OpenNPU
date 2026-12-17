`timescale 1ns/1ps
module opennpu_page_control #(parameter integer COMMANDS = 256) (
    input wire clk, rst_n,
    input wire page_valid, output wire page_ready, input wire [47:0] page_count,
    input wire record_valid, output wire record_ready, input wire [511:0] record_data,
    input wire seal_valid, output wire seal_ready, input wire seal_error,
    output wire start_valid, input wire start_ready, output reg [47:0] start_count,
    output wire [2:0] head_valid, input wire [2:0] head_ready,
    output wire [143:0] head_wait, output wire [1343:0] head_payload,
    output wire [11:0] head_read_groups, head_write_groups,
    input wire batch_done_valid, output wire batch_done_ready, input wire batch_done_error,
    output wire done_valid, input wire done_ready, output reg done_error
);
    localparam integer ADDR_W = COMMANDS > 1 ? $clog2(COMMANDS) : 1;
    localparam [2:0] IDLE=0, LOAD=1, START=2, EXEC=3, DONE=4;
    reg [2:0] state;
    reg [15:0] seen [0:2];
    reg [ADDR_W-1:0] wr_ptr [0:2], rd_ptr [0:2];
    reg [15:0] unread [0:2];
    wire [17:0] total = {2'd0,page_count[15:0]} + {2'd0,page_count[31:16]}
                      + {2'd0,page_count[47:32]};
    wire [1:0] lane = record_data[57:56];
    wire [2:0] valid_dep, lane_full;
    wire record_ok = lane < 3 && record_data[63:58] == 0 && (&valid_dep)
                     && !lane_full[lane];

    assign page_ready = rst_n && state == IDLE;
    assign record_ready = rst_n && state == LOAD;
    assign seal_ready = record_ready && !record_valid;
    assign start_valid = rst_n && state == START;
    assign batch_done_ready = rst_n && state == EXEC;
    assign done_valid = rst_n && state == DONE;

    reg [1:0] rr_prio, returned_lane;
    reg returning;
    reg [2:0] full, shadow_full;

    // Count total occupancy (head + shadow + in-flight BRAM read) per engine (max 2)
    wire [2:0] want_fetch;
    for (genvar e=0; e<3; e=e+1) begin : need_chk
        wire inflight = returning && (returned_lane == 2'(e));
        wire [1:0] occ = {1'b0, full[e]} + {1'b0, shadow_full[e]} + {1'b0, inflight}
                         - {1'b0, (full[e] && head_ready[e])};
        assign want_fetch[e] = (unread[e] != 0) && (occ < 2'd2);
    end

    // Demand-driven priority refill: prioritize completely empty heads first, then shadow refills
    reg fetch_found;
    reg [1:0] pick_lane;
    always @* begin
        fetch_found = 1'b0;
        pick_lane = 2'd0;
        // Pass 1: empty head (highest urgency)
        for (integer o = 0; o < 3; o = o + 1) begin
            integer l;
            l = (int'(rr_prio) + o) % 3;
            if (!fetch_found && want_fetch[l] && !full[l]) begin
                fetch_found = 1'b1;
                pick_lane = l[1:0];
            end
        end
        // Pass 2: prefetch shadow slot
        for (integer o = 0; o < 3; o = o + 1) begin
            integer l;
            l = (int'(rr_prio) + o) % 3;
            if (!fetch_found && want_fetch[l]) begin
                fetch_found = 1'b1;
                pick_lane = l[1:0];
            end
        end
    end

    wire fetch = rst_n && state == EXEC && !batch_done_valid && fetch_found;
    wire store = record_valid && record_ready && !done_error && record_ok;
    (* ram_style="block" *) reg [511:0] records [0:COMMANDS-1];
    reg [511:0] ram_q;
    always @(posedge clk) begin
        if (store) records[wr_ptr[lane]] <= record_data;
        if (fetch) ram_q <= records[rd_ptr[pick_lane]];
    end

    for (genvar e=0; e<3; e=e+1) begin : engine
        wire [15:0] wait_for_lane = record_data[16*e+:16];
        assign valid_dep[e] = lane == e ? wait_for_lane == 0 : wait_for_lane <= seen[e];
        assign lane_full[e] = seen[e] == start_count[16*e+:16];
        wire [ADDR_W-1:0] base = e == 0 ? 0 : e == 1 ? ADDR_W'(page_count[15:0])
                                     : ADDR_W'(page_count[15:0] + page_count[31:16]);
        reg [511:0] head, shadow;
        assign head_valid[e] = rst_n && state == EXEC && full[e];
        assign head_wait[48*e+:48] = head[47:0];
        assign head_read_groups[4*e+:4] = head[51:48];
        assign head_write_groups[4*e+:4] = head[55:52];
        assign head_payload[448*e+:448] = head[511:64];

        wire ret_here = returning && (returned_lane == 2'(e));
        wire pop_here = full[e] && head_ready[e];

        always @(posedge clk) begin
            if (page_valid && page_ready) begin
                seen[e] <= 0;
                unread[e] <= page_count[16*e+:16];
                wr_ptr[e] <= base;
                rd_ptr[e] <= base;
            end else begin
                if (store && lane == e) begin
                    seen[e] <= seen[e] + 1'b1;
                    wr_ptr[e] <= wr_ptr[e] + 1'b1;
                end
                if (fetch && pick_lane == 2'(e)) begin
                    unread[e] <= unread[e] - 1'b1;
                    rd_ptr[e] <= rd_ptr[e] + 1'b1;
                end
            end
            if (!rst_n || state != EXEC || batch_done_valid) begin
                full[e] <= 1'b0;
                shadow_full[e] <= 1'b0;
            end else begin
                case ({full[e], shadow_full[e], pop_here, ret_here})
                    // head empty: returning word goes straight to head
                    4'b0001: begin head <= ram_q; full[e] <= 1'b1; end
                    // head full, shadow empty, no pop, ret: goes to shadow
                    4'b1001: begin shadow <= ram_q; shadow_full[e] <= 1'b1; end
                    // head full, shadow empty, pop, no ret: head empties
                    4'b1010: begin full[e] <= 1'b0; end
                    // head full, shadow empty, pop + ret: bypass straight into head!
                    4'b1011: begin head <= ram_q; full[e] <= 1'b1; end
                    // both full, pop, no ret: instant 0-cycle shadow -> head promotion!
                    4'b1110: begin head <= shadow; shadow_full[e] <= 1'b0; end
                    // both full, pop + ret: shadow -> head AND ret -> shadow!
                    4'b1111: begin head <= shadow; shadow <= ram_q; end
                    default: ;
                endcase
            end
        end
    end

    always @(posedge clk) begin
        if (!rst_n || state != EXEC) begin
            returning <= 0;
            rr_prio <= 0;
        end else begin
            returning <= fetch;
            returned_lane <= pick_lane;
            if (fetch) rr_prio <= (pick_lane == 2'd2) ? 2'd0 : (pick_lane + 2'd1);
        end
        if (!rst_n) begin
            state <= IDLE;
            done_error <= 0;
            start_count <= 0;
        end else case (state)
            IDLE: if (page_valid) begin
                start_count <= page_count;
                done_error <= total == 0 || {14'd0, total} > COMMANDS;
                state <= LOAD;
            end
            LOAD: if (record_valid) begin
                if (!record_ok) done_error <= 1;
            end else if (seal_valid) begin
                if (seal_error || done_error || !(&lane_full)) begin
                    done_error <= 1;
                    state <= DONE;
                end else state <= START;
            end
            START: if (start_ready) state <= EXEC;
            EXEC: if (batch_done_valid) begin
                done_error <= batch_done_error;
                state <= DONE;
            end
            DONE: if (done_ready) state <= IDLE;
            default: state <= IDLE;
        endcase
    end
endmodule
