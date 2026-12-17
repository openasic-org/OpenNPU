`timescale 1ns/1ps
module opennpu_vpu_vec_fifo16 #(
    parameter integer DATA_W = 256,
    parameter bit     USE_CONST_LOAD = 1
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire              clear,
    input  wire              const_load = 1'b0,
    input  wire [DATA_W-1:0] const_data = {DATA_W{1'b0}},
    input  wire              push,
    input  wire [DATA_W-1:0] din,
    input  wire              pop,
    output wire              out_valid,
    output wire [DATA_W-1:0] out_data,
    output wire [4:0]        count
);
    (* ram_style = "distributed" *) reg [DATA_W-1:0] mem [0:15];
    reg [DATA_W-1:0] out_q;
    reg [3:0] head, tail;
    reg [4:0] cnt;

    assign out_valid = (cnt != 5'd0);
    assign out_data  = out_q;
    assign count     = cnt;

    wire              do_push   = push && (cnt < 5'd16);
    wire              do_pop    = pop  && (cnt != 5'd0);
    wire [3:0]        head_next = head + 4'd1;
    wire              ld_const  = USE_CONST_LOAD && clear && const_load;
    wire              ld_din    = !clear && ((do_push && !do_pop && (cnt == 5'd0)) || (do_push && do_pop && (cnt == 5'd1)));
    wire              ld_mem    = !clear && do_pop && (cnt > 5'd1);
    wire              out_q_en  = ld_const || ld_din || ld_mem;
    wire [DATA_W-1:0] out_q_nxt = ld_const ? const_data : (ld_din ? din : mem[head_next]);

    always @(posedge clk) begin
        if (!rst_n) begin
            head <= 4'd0;
            tail <= 4'd0;
            cnt  <= 5'd0;
        end else begin
            if (out_q_en) out_q <= out_q_nxt;
            if (clear) begin
                head <= 4'd0;
                tail <= 4'd0;
                cnt  <= 5'd0;
            end else begin
                if (do_push) begin
                    mem[tail] <= din;
                    tail      <= tail + 4'd1;
                end
                if (do_pop) head <= head_next;
                cnt <= cnt + (do_push ? 5'd1 : 5'd0) - (do_pop ? 5'd1 : 5'd0);
            end
        end
    end
endmodule
