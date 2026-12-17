`timescale 1ns/1ps
module opennpu_read_credit_queue #(parameter integer DATA_W=128) (
    input wire clk, rst_n, issue,
    output wire credit,
    input wire push,
    input wire [DATA_W-1:0] payload,
    output wire valid,
    input wire ready,
    output wire [DATA_W-1:0] data
);
    // Reserved includes both the BRAM pipeline and the entries already queued.
    // A response always has a slot when it comes out of the BRAM.
    reg [1:0] reserved, occupancy;
    reg [DATA_W-1:0] entries [0:2];
    wire pop = valid && ready;
    wire [1:0] remaining = occupancy - {1'b0,pop};

    assign valid = rst_n && occupancy != 0;
    assign credit = reserved != 3;
    assign data = entries[0];

    always @(posedge clk) begin
        if (!rst_n) begin
            reserved <= 0;
            occupancy <= 0;
        end else begin
            case ({issue,pop})
                2'b10: reserved <= reserved + 2'd1;
                2'b01: reserved <= reserved - 2'd1;
                default: ;
            endcase
            occupancy <= remaining + {1'b0,push};
        end
    end

    for (genvar i=0; i<2; i++) begin: slot
        always @(posedge clk) begin
            if (push && remaining == i) entries[i] <= payload;
            else if (pop) entries[i] <= entries[i+1];
        end
    end
    always @(posedge clk)
        if (push && remaining == 2) entries[2] <= payload;
endmodule
