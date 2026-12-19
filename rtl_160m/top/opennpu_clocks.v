`timescale 1ns/1ps
module opennpu_clocks (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 reference_clk CLK" *)
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME reference_clk, FREQ_HZ 99990005" *)
    input wire reference_clk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 resetn RST" *)
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME resetn, POLARITY ACTIVE_LOW" *)
    input wire resetn,
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 shell_clk CLK" *)
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME shell_clk, FREQ_HZ 159984008, PHASE 0.0" *)
    output wire shell_clk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 matrix_clk CLK" *)
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME matrix_clk, FREQ_HZ 319968016, PHASE 0.0" *)
    output wire matrix_clk,
    output wire locked
);
    wire fast_raw, feedback_raw, feedback, release_clk;
    BUFG feedback_buffer (.I(feedback_raw), .O(feedback));
    MMCME4_ADV #(
        .CLKIN1_PERIOD(10.001000),
        .CLKFBOUT_MULT_F(64.000),
        .CLKOUT0_DIVIDE_F(4.000),
        .DIVCLK_DIVIDE(5),
        .COMPENSATION("AUTO")
    ) mmcm (
        .CLKIN1(reference_clk), .CLKIN2(1'b0), .CLKINSEL(1'b1),
        .CLKFBIN(feedback), .CLKFBOUT(feedback_raw), .CLKOUT0(fast_raw),
        .LOCKED(locked), .RST(!resetn), .PWRDWN(1'b0),
        .CDDCREQ(1'b0), .DADDR(7'd0), .DCLK(1'b0), .DEN(1'b0),
        .DI(16'd0), .DWE(1'b0), .PSCLK(1'b0), .PSEN(1'b0), .PSINCDEC(1'b0)
    );

    BUFG release_buffer (.I(fast_raw), .O(release_clk));
    wire async_clear = !resetn || !locked;
    (* ASYNC_REG = "TRUE" *) reg [1:0] release_sync = 2'b11;
    always @(posedge release_clk or posedge async_clear)
        if (async_clear) release_sync <= 2'b11;
        else release_sync <= {release_sync[0], 1'b0};

    BUFGCE_DIV #(.BUFGCE_DIVIDE(1), .SIM_DEVICE("ULTRASCALE_PLUS")) fast_buffer (
        .I(fast_raw), .CLR(release_sync[1]), .CE(1'b1), .O(matrix_clk)
    );
    BUFGCE_DIV #(.BUFGCE_DIVIDE(2), .SIM_DEVICE("ULTRASCALE_PLUS")) slow_buffer (
        .I(fast_raw), .CLR(release_sync[1]), .CE(1'b1), .O(shell_clk)
    );
endmodule
