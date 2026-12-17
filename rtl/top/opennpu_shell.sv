`timescale 1ns/1ps
module opennpu_shell #(
  parameter integer MAX_BURST_BEATS = 128,
  parameter integer PA_W            = 40
) (
  (* X_INTERFACE_INFO="xilinx.com:signal:clock:1.0 mat_clk CLK",
     X_INTERFACE_PARAMETER="FREQ_HZ 333300000" *) input wire mat_clk,
  (* X_INTERFACE_INFO="xilinx.com:signal:clock:1.0 core_clk CLK",
     X_INTERFACE_PARAMETER="ASSOCIATED_BUSIF S_AXI:M_AXI:M_AXI_HP1:M_AXI_HP2:M_AXI_HP3:M_AXI_HPC0:M_AXI_HPC1, ASSOCIATED_RESET core_resetn, FREQ_HZ 166650000" *) input wire core_clk,
  (* X_INTERFACE_INFO="xilinx.com:signal:reset:1.0 core_resetn RST",
     X_INTERFACE_PARAMETER="POLARITY ACTIVE_LOW" *) input wire core_resetn,

  // S_AXI (AXI4-Lite Control, 19 ports)
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI AWADDR",
     X_INTERFACE_PARAMETER="PROTOCOL AXI4LITE, DATA_WIDTH 32, ADDR_WIDTH 12, READ_WRITE_MODE READ_WRITE, FREQ_HZ 166650000" *) input wire [11:0] s_axi_awaddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI AWPROT" *)  input  wire [2:0]  s_axi_awprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI AWVALID" *) input  wire        s_axi_awvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI AWREADY" *) output wire        s_axi_awready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI WDATA" *)   input  wire [31:0] s_axi_wdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI WSTRB" *)   input  wire [3:0]  s_axi_wstrb,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI WVALID" *)  input  wire        s_axi_wvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI WREADY" *)  output wire        s_axi_wready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI BRESP" *)   output wire [1:0]  s_axi_bresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI BVALID" *)  output wire        s_axi_bvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI BREADY" *)  input  wire        s_axi_bready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI ARADDR" *)  input  wire [11:0] s_axi_araddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI ARPROT" *)  input  wire [2:0]  s_axi_arprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI ARVALID" *) input  wire        s_axi_arvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI ARREADY" *) output wire        s_axi_arready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI RDATA" *)   output wire [31:0] s_axi_rdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI RRESP" *)   output wire [1:0]  s_axi_rresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI RVALID" *)  output wire        s_axi_rvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 S_AXI RREADY" *)  input  wire        s_axi_rready,

  // M_AXI (Port 0: HP0, Full 128-bit RW AXI4, 40-bit PA, 37 ports)
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARADDR" *)  output wire [PA_W-1:0] m_axi_araddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARLEN" *)   output wire [7:0]      m_axi_arlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARSIZE" *)  output wire [2:0]      m_axi_arsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARBURST" *) output wire [1:0]      m_axi_arburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARID" *)    output wire [3:0]      m_axi_arid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARLOCK" *)  output wire            m_axi_arlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARCACHE" *) output wire [3:0]      m_axi_arcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARPROT" *)  output wire [2:0]      m_axi_arprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARQOS" *)   output wire [3:0]      m_axi_arqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARVALID" *) output wire            m_axi_arvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI ARREADY" *) input  wire            m_axi_arready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI RDATA" *)   input  wire [127:0]    m_axi_rdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI RRESP" *)   input  wire [1:0]      m_axi_rresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI RID" *)     input  wire [3:0]      m_axi_rid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI RLAST" *)   input  wire            m_axi_rlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI RVALID" *)  input  wire            m_axi_rvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI RREADY" *)  output wire            m_axi_rready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWADDR",
     X_INTERFACE_PARAMETER="PROTOCOL AXI4, DATA_WIDTH 128, ADDR_WIDTH 40, READ_WRITE_MODE READ_WRITE, FREQ_HZ 166650000" *) output wire [PA_W-1:0] m_axi_awaddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWLEN" *)   output wire [7:0]      m_axi_awlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWSIZE" *)  output wire [2:0]      m_axi_awsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWBURST" *) output wire [1:0]      m_axi_awburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWID" *)    output wire [3:0]      m_axi_awid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWLOCK" *)  output wire            m_axi_awlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWCACHE" *) output wire [3:0]      m_axi_awcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWPROT" *)  output wire [2:0]      m_axi_awprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWQOS" *)   output wire [3:0]      m_axi_awqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWVALID" *) output wire            m_axi_awvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI AWREADY" *) input  wire            m_axi_awready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI WDATA" *)   output wire [127:0]    m_axi_wdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI WSTRB" *)   output wire [15:0]     m_axi_wstrb,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI WLAST" *)   output wire            m_axi_wlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI WVALID" *)  output wire            m_axi_wvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI WREADY" *)  input  wire            m_axi_wready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI BRESP" *)   input  wire [1:0]      m_axi_bresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI BID" *)     input  wire [3:0]      m_axi_bid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI BVALID" *)  input  wire            m_axi_bvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI BREADY" *)  output wire            m_axi_bready,

  // M_AXI_HP1 (Port 1: HP1, Full 128-bit RW AXI4, 40-bit PA, 37 ports)
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARADDR" *)  output wire [PA_W-1:0] hp1_araddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARLEN" *)   output wire [7:0]      hp1_arlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARSIZE" *)  output wire [2:0]      hp1_arsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARBURST" *) output wire [1:0]      hp1_arburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARID" *)    output wire [3:0]      hp1_arid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARLOCK" *)  output wire            hp1_arlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARCACHE" *) output wire [3:0]      hp1_arcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARPROT" *)  output wire [2:0]      hp1_arprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARQOS" *)   output wire [3:0]      hp1_arqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARVALID" *) output wire            hp1_arvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 ARREADY" *) input  wire            hp1_arready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 RDATA" *)   input  wire [127:0]    hp1_rdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 RRESP" *)   input  wire [1:0]      hp1_rresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 RID" *)     input  wire [3:0]      hp1_rid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 RLAST" *)   input  wire            hp1_rlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 RVALID" *)  input  wire            hp1_rvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 RREADY" *)  output wire            hp1_rready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWADDR",
     X_INTERFACE_PARAMETER="PROTOCOL AXI4, DATA_WIDTH 128, ADDR_WIDTH 40, READ_WRITE_MODE READ_WRITE, FREQ_HZ 166650000" *) output wire [PA_W-1:0] hp1_awaddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWLEN" *)   output wire [7:0]      hp1_awlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWSIZE" *)  output wire [2:0]      hp1_awsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWBURST" *) output wire [1:0]      hp1_awburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWID" *)    output wire [3:0]      hp1_awid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWLOCK" *)  output wire            hp1_awlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWCACHE" *) output wire [3:0]      hp1_awcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWPROT" *)  output wire [2:0]      hp1_awprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWQOS" *)   output wire [3:0]      hp1_awqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWVALID" *) output wire            hp1_awvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 AWREADY" *) input  wire            hp1_awready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 WDATA" *)   output wire [127:0]    hp1_wdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 WSTRB" *)   output wire [15:0]     hp1_wstrb,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 WLAST" *)   output wire            hp1_wlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 WVALID" *)  output wire            hp1_wvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 WREADY" *)  input  wire            hp1_wready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 BRESP" *)   input  wire [1:0]      hp1_bresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 BID" *)     input  wire [3:0]      hp1_bid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 BVALID" *)  input  wire            hp1_bvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP1 BREADY" *)  output wire            hp1_bready,

  // M_AXI_HP2 (Port 2: HP2, Full 128-bit RW AXI4, 40-bit PA, 37 ports)
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARADDR" *)  output wire [PA_W-1:0] hp2_araddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARLEN" *)   output wire [7:0]      hp2_arlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARSIZE" *)  output wire [2:0]      hp2_arsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARBURST" *) output wire [1:0]      hp2_arburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARID" *)    output wire [3:0]      hp2_arid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARLOCK" *)  output wire            hp2_arlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARCACHE" *) output wire [3:0]      hp2_arcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARPROT" *)  output wire [2:0]      hp2_arprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARQOS" *)   output wire [3:0]      hp2_arqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARVALID" *) output wire            hp2_arvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 ARREADY" *) input  wire            hp2_arready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 RDATA" *)   input  wire [127:0]    hp2_rdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 RRESP" *)   input  wire [1:0]      hp2_rresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 RID" *)     input  wire [3:0]      hp2_rid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 RLAST" *)   input  wire            hp2_rlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 RVALID" *)  input  wire            hp2_rvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 RREADY" *)  output wire            hp2_rready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWADDR",
     X_INTERFACE_PARAMETER="PROTOCOL AXI4, DATA_WIDTH 128, ADDR_WIDTH 40, READ_WRITE_MODE READ_WRITE, FREQ_HZ 166650000" *) output wire [PA_W-1:0] hp2_awaddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWLEN" *)   output wire [7:0]      hp2_awlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWSIZE" *)  output wire [2:0]      hp2_awsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWBURST" *) output wire [1:0]      hp2_awburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWID" *)    output wire [3:0]      hp2_awid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWLOCK" *)  output wire            hp2_awlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWCACHE" *) output wire [3:0]      hp2_awcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWPROT" *)  output wire [2:0]      hp2_awprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWQOS" *)   output wire [3:0]      hp2_awqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWVALID" *) output wire            hp2_awvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 AWREADY" *) input  wire            hp2_awready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 WDATA" *)   output wire [127:0]    hp2_wdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 WSTRB" *)   output wire [15:0]     hp2_wstrb,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 WLAST" *)   output wire            hp2_wlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 WVALID" *)  output wire            hp2_wvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 WREADY" *)  input  wire            hp2_wready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 BRESP" *)   input  wire [1:0]      hp2_bresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 BID" *)     input  wire [3:0]      hp2_bid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 BVALID" *)  input  wire            hp2_bvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP2 BREADY" *)  output wire            hp2_bready,

  // M_AXI_HP3 (Port 3: HP3, Full 128-bit RW AXI4, 40-bit PA, 37 ports)
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARADDR" *)  output wire [PA_W-1:0] hp3_araddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARLEN" *)   output wire [7:0]      hp3_arlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARSIZE" *)  output wire [2:0]      hp3_arsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARBURST" *) output wire [1:0]      hp3_arburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARID" *)    output wire [3:0]      hp3_arid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARLOCK" *)  output wire            hp3_arlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARCACHE" *) output wire [3:0]      hp3_arcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARPROT" *)  output wire [2:0]      hp3_arprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARQOS" *)   output wire [3:0]      hp3_arqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARVALID" *) output wire            hp3_arvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 ARREADY" *) input  wire            hp3_arready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 RDATA" *)   input  wire [127:0]    hp3_rdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 RRESP" *)   input  wire [1:0]      hp3_rresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 RID" *)     input  wire [3:0]      hp3_rid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 RLAST" *)   input  wire            hp3_rlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 RVALID" *)  input  wire            hp3_rvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 RREADY" *)  output wire            hp3_rready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWADDR",
     X_INTERFACE_PARAMETER="PROTOCOL AXI4, DATA_WIDTH 128, ADDR_WIDTH 40, READ_WRITE_MODE READ_WRITE, FREQ_HZ 166650000" *) output wire [PA_W-1:0] hp3_awaddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWLEN" *)   output wire [7:0]      hp3_awlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWSIZE" *)  output wire [2:0]      hp3_awsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWBURST" *) output wire [1:0]      hp3_awburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWID" *)    output wire [3:0]      hp3_awid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWLOCK" *)  output wire            hp3_awlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWCACHE" *) output wire [3:0]      hp3_awcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWPROT" *)  output wire [2:0]      hp3_awprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWQOS" *)   output wire [3:0]      hp3_awqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWVALID" *) output wire            hp3_awvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 AWREADY" *) input  wire            hp3_awready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 WDATA" *)   output wire [127:0]    hp3_wdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 WSTRB" *)   output wire [15:0]     hp3_wstrb,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 WLAST" *)   output wire            hp3_wlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 WVALID" *)  output wire            hp3_wvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 WREADY" *)  input  wire            hp3_wready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 BRESP" *)   input  wire [1:0]      hp3_bresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 BID" *)     input  wire [3:0]      hp3_bid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 BVALID" *)  input  wire            hp3_bvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HP3 BREADY" *)  output wire            hp3_bready,

  // M_AXI_HPC0 (Port 4: HPC0, Full 128-bit RW AXI4, 40-bit PA, non-snooping, 37 ports)
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARADDR" *)  output wire [PA_W-1:0] hpc0_araddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARLEN" *)   output wire [7:0]      hpc0_arlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARSIZE" *)  output wire [2:0]      hpc0_arsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARBURST" *) output wire [1:0]      hpc0_arburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARID" *)    output wire [3:0]      hpc0_arid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARLOCK" *)  output wire            hpc0_arlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARCACHE" *) output wire [3:0]      hpc0_arcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARPROT" *)  output wire [2:0]      hpc0_arprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARQOS" *)   output wire [3:0]      hpc0_arqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARVALID" *) output wire            hpc0_arvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 ARREADY" *) input  wire            hpc0_arready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 RDATA" *)   input  wire [127:0]    hpc0_rdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 RRESP" *)   input  wire [1:0]      hpc0_rresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 RID" *)     input  wire [3:0]      hpc0_rid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 RLAST" *)   input  wire            hpc0_rlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 RVALID" *)  input  wire            hpc0_rvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 RREADY" *)  output wire            hpc0_rready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWADDR",
     X_INTERFACE_PARAMETER="PROTOCOL AXI4, DATA_WIDTH 128, ADDR_WIDTH 40, READ_WRITE_MODE READ_WRITE, FREQ_HZ 166650000" *) output wire [PA_W-1:0] hpc0_awaddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWLEN" *)   output wire [7:0]      hpc0_awlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWSIZE" *)  output wire [2:0]      hpc0_awsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWBURST" *) output wire [1:0]      hpc0_awburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWID" *)    output wire [3:0]      hpc0_awid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWLOCK" *)  output wire            hpc0_awlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWCACHE" *) output wire [3:0]      hpc0_awcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWPROT" *)  output wire [2:0]      hpc0_awprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWQOS" *)   output wire [3:0]      hpc0_awqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWVALID" *) output wire            hpc0_awvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 AWREADY" *) input  wire            hpc0_awready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 WDATA" *)   output wire [127:0]    hpc0_wdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 WSTRB" *)   output wire [15:0]     hpc0_wstrb,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 WLAST" *)   output wire            hpc0_wlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 WVALID" *)  output wire            hpc0_wvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 WREADY" *)  input  wire            hpc0_wready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 BRESP" *)   input  wire [1:0]      hpc0_bresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 BID" *)     input  wire [3:0]      hpc0_bid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 BVALID" *)  input  wire            hpc0_bvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC0 BREADY" *)  output wire            hpc0_bready,

  // M_AXI_HPC1 (Port 5: HPC1, Full 128-bit RW AXI4, 40-bit PA, non-snooping, 37 ports)
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARADDR" *)  output wire [PA_W-1:0] hpc1_araddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARLEN" *)   output wire [7:0]      hpc1_arlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARSIZE" *)  output wire [2:0]      hpc1_arsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARBURST" *) output wire [1:0]      hpc1_arburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARID" *)    output wire [3:0]      hpc1_arid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARLOCK" *)  output wire            hpc1_arlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARCACHE" *) output wire [3:0]      hpc1_arcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARPROT" *)  output wire [2:0]      hpc1_arprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARQOS" *)   output wire [3:0]      hpc1_arqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARVALID" *) output wire            hpc1_arvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 ARREADY" *) input  wire            hpc1_arready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 RDATA" *)   input  wire [127:0]    hpc1_rdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 RRESP" *)   input  wire [1:0]      hpc1_rresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 RID" *)     input  wire [3:0]      hpc1_rid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 RLAST" *)   input  wire            hpc1_rlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 RVALID" *)  input  wire            hpc1_rvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 RREADY" *)  output wire            hpc1_rready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWADDR",
     X_INTERFACE_PARAMETER="PROTOCOL AXI4, DATA_WIDTH 128, ADDR_WIDTH 40, READ_WRITE_MODE READ_WRITE, FREQ_HZ 166650000" *) output wire [PA_W-1:0] hpc1_awaddr,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWLEN" *)   output wire [7:0]      hpc1_awlen,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWSIZE" *)  output wire [2:0]      hpc1_awsize,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWBURST" *) output wire [1:0]      hpc1_awburst,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWID" *)    output wire [3:0]      hpc1_awid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWLOCK" *)  output wire            hpc1_awlock,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWCACHE" *) output wire [3:0]      hpc1_awcache,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWPROT" *)  output wire [2:0]      hpc1_awprot,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWQOS" *)   output wire [3:0]      hpc1_awqos,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWVALID" *) output wire            hpc1_awvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 AWREADY" *) input  wire            hpc1_awready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 WDATA" *)   output wire [127:0]    hpc1_wdata,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 WSTRB" *)   output wire [15:0]     hpc1_wstrb,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 WLAST" *)   output wire            hpc1_wlast,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 WVALID" *)  output wire            hpc1_wvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 WREADY" *)  input  wire            hpc1_wready,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 BRESP" *)   input  wire [1:0]      hpc1_bresp,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 BID" *)     input  wire [3:0]      hpc1_bid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 BVALID" *)  input  wire            hpc1_bvalid,
  (* X_INTERFACE_INFO="xilinx.com:interface:aximm:1.0 M_AXI_HPC1 BREADY" *)  output wire            hpc1_bready,

  (* X_INTERFACE_INFO="xilinx.com:signal:interrupt:1.0 irq INTERRUPT",
     X_INTERFACE_PARAMETER="SENSITIVITY LEVEL_HIGH" *) output wire irq
);

  // Static AXI4 attributes for all 6x 128-bit (16-byte = 2^4) INCR HP0..3 + non-snooping HPC0..1 masters (§3.3)
  assign m_axi_arsize  = 3'd4; assign m_axi_arburst = 2'b01; assign m_axi_arid    = 4'd0;
  assign m_axi_arlock  = 1'b0; assign m_axi_arcache = 4'b0011; assign m_axi_arprot = 3'b010; assign m_axi_arqos = 4'd0;
  assign m_axi_awsize  = 3'd4; assign m_axi_awburst = 2'b01; assign m_axi_awid    = 4'd0;
  assign m_axi_awlock  = 1'b0; assign m_axi_awcache = 4'b0011; assign m_axi_awprot = 3'b010; assign m_axi_awqos = 4'd0;

  assign hp1_arsize    = 3'd4; assign hp1_arburst   = 2'b01; assign hp1_arid      = 4'd0;
  assign hp1_arlock    = 1'b0; assign hp1_arcache   = 4'b0011; assign hp1_arprot   = 3'b010; assign hp1_arqos   = 4'd0;
  assign hp1_awsize    = 3'd4; assign hp1_awburst   = 2'b01; assign hp1_awid      = 4'd0;
  assign hp1_awlock    = 1'b0; assign hp1_awcache   = 4'b0011; assign hp1_awprot   = 3'b010; assign hp1_awqos   = 4'd0;

  assign hp2_arsize    = 3'd4; assign hp2_arburst   = 2'b01; assign hp2_arid      = 4'd0;
  assign hp2_arlock    = 1'b0; assign hp2_arcache   = 4'b0011; assign hp2_arprot   = 3'b010; assign hp2_arqos   = 4'd0;
  assign hp2_awsize    = 3'd4; assign hp2_awburst   = 2'b01; assign hp2_awid      = 4'd0;
  assign hp2_awlock    = 1'b0; assign hp2_awcache   = 4'b0011; assign hp2_awprot   = 3'b010; assign hp2_awqos   = 4'd0;

  assign hp3_arsize    = 3'd4; assign hp3_arburst   = 2'b01; assign hp3_arid      = 4'd0;
  assign hp3_arlock    = 1'b0; assign hp3_arcache   = 4'b0011; assign hp3_arprot   = 3'b010; assign hp3_arqos   = 4'd0;
  assign hp3_awsize    = 3'd4; assign hp3_awburst   = 2'b01; assign hp3_awid      = 4'd0;
  assign hp3_awlock    = 1'b0; assign hp3_awcache   = 4'b0011; assign hp3_awprot   = 3'b010; assign hp3_awqos   = 4'd0;

  assign hpc0_arsize   = 3'd4; assign hpc0_arburst  = 2'b01; assign hpc0_arid     = 4'd0;
  assign hpc0_arlock   = 1'b0; assign hpc0_arcache  = 4'b0011; assign hpc0_arprot  = 3'b010; assign hpc0_arqos  = 4'd0;
  assign hpc0_awsize   = 3'd4; assign hpc0_awburst  = 2'b01; assign hpc0_awid     = 4'd0;
  assign hpc0_awlock   = 1'b0; assign hpc0_awcache  = 4'b0011; assign hpc0_awprot  = 3'b010; assign hpc0_awqos  = 4'd0;

  assign hpc1_arsize   = 3'd4; assign hpc1_arburst  = 2'b01; assign hpc1_arid     = 4'd0;
  assign hpc1_arlock   = 1'b0; assign hpc1_arcache  = 4'b0011; assign hpc1_arprot  = 3'b010; assign hpc1_arqos  = 4'd0;
  assign hpc1_awsize   = 3'd4; assign hpc1_awburst  = 2'b01; assign hpc1_awid     = 4'd0;
  assign hpc1_awlock   = 1'b0; assign hpc1_awcache  = 4'b0011; assign hpc1_awprot  = 3'b010; assign hpc1_awqos  = 4'd0;

  // Internal Core <-> Segment MMU wires (32-bit VA & 0x000..0x0FF AXI-Lite)
  wire [11:0]  core_awaddr, core_araddr;
  wire [2:0]   core_awprot, core_arprot;
  wire         core_awvalid, core_awready, core_wvalid, core_wready;
  wire [31:0]  core_wdata, core_rdata;
  wire [3:0]   core_wstrb;
  wire [1:0]   core_bresp, core_rresp;
  wire         core_bvalid, core_bready, core_arvalid, core_arready, core_rvalid, core_rready;

  // 6-port Read channels (HP0..3 + HPC0..1 -> core N_AXI_RD_PORTS=6)
  wire [191:0] core_rd_araddr;
  wire [47:0]  core_rd_arlen;
  wire [5:0]   core_rd_arvalid, core_rd_arready, core_rd_rready, core_rd_rvalid, core_rd_rlast;
  wire [767:0] core_rd_rdata;
  wire [11:0]  core_rd_rresp;
  wire [23:0]  core_rd_rid;

  // 4-port Write channels (HP0..3 -> core write master; HPC0..1 write ports cleanly tied idle at MMU core-side)
  wire [127:0] core_wr_awaddr;
  wire [31:0]  core_wr_awlen;
  wire [3:0]   core_wr_awvalid, core_wr_awready, core_wr_wvalid, core_wr_wready, core_wr_wlast;
  wire [3:0]   core_wr_bvalid, core_wr_bready;
  wire [511:0] core_wr_wdata;
  wire [63:0]  core_wr_wstrb;
  wire [7:0]   core_wr_bresp;
  wire [15:0]  core_wr_bid;

  wire [1:0]   unused_hpc_awready, unused_hpc_wready, unused_hpc_bvalid;
  wire [3:0]   unused_hpc_bresp;
  wire [7:0]   unused_hpc_bid;

  wire         core_irq;
  wire         mmu_fault_irq;

  // Synthesis- and simulation-visible parameter guard: ZCU102 IP metadata declares ADDR_WIDTH 40
  generate
    if (PA_W != 40) begin : g_illegal_shell_paw
      illegal_zcu102_opennpu_paged_shell_pa_w_must_be_40 u_shell_param_guard();
    end
  endgenerate

  // - core_start_pulse asserts on the exact cycle core_bvalid rises with OKAY for START (0x000, ctrl==1),
  //   which is the exact same cycle start_pending/task_valid asserts in opennpu_axil_control.sv.
  // - core_busy_eff = core_busy_q || core_start_pulse eliminates any 1-cycle gap on E+1 (independent of BREADY).
  // - Clears on core_irq (strictly done_valid || fatal).
  wire [31:0]  core_wmask       = {{8{core_wstrb[3]}}, {8{core_wstrb[2]}},
                                   {8{core_wstrb[1]}}, {8{core_wstrb[0]}}};
  wire         core_wr_is_start = (core_awaddr == 12'h000) && ((core_wdata & core_wmask) == 32'd1);
  reg          core_bvalid_d1;
  reg          core_busy_q;
  wire         core_start_pulse = core_bvalid && !core_bvalid_d1 && (core_bresp == 2'b00) && core_wr_is_start && !core_irq;
  wire         core_busy_eff    = core_busy_q || core_start_pulse;
  always @(posedge core_clk) begin
    if (!core_resetn) begin
      core_bvalid_d1 <= 1'b0;
      core_busy_q    <= 1'b0;
    end else begin
      core_bvalid_d1 <= core_bvalid;
      if (core_irq) begin
        core_busy_q <= 1'b0;
      end else if (core_start_pulse) begin
        core_busy_q <= 1'b1;
      end
    end
  end

  assign irq = core_irq || mmu_fault_irq;

  opennpu_seg_mmu #(
    .PA_W(PA_W),
    .N_PORTS(6),
    .N_CTX(4),
    .DATA_W(128),
    .ID_W(4),
    .MAX_OUTSTANDING(16)
  ) u_seg_mmu (
    .clk                (core_clk),
    .rst_n              (core_resetn),
    .core_busy          (core_busy_eff),
    // External S_AXI
    .s_axi_awaddr       (s_axi_awaddr),
    .s_axi_awprot       (s_axi_awprot),
    .s_axi_awvalid      (s_axi_awvalid),
    .s_axi_awready      (s_axi_awready),
    .s_axi_wdata        (s_axi_wdata),
    .s_axi_wstrb        (s_axi_wstrb),
    .s_axi_wvalid       (s_axi_wvalid),
    .s_axi_wready       (s_axi_wready),
    .s_axi_bresp        (s_axi_bresp),
    .s_axi_bvalid       (s_axi_bvalid),
    .s_axi_bready       (s_axi_bready),
    .s_axi_araddr       (s_axi_araddr),
    .s_axi_arprot       (s_axi_arprot),
    .s_axi_arvalid      (s_axi_arvalid),
    .s_axi_arready      (s_axi_arready),
    .s_axi_rdata        (s_axi_rdata),
    .s_axi_rresp        (s_axi_rresp),
    .s_axi_rvalid       (s_axi_rvalid),
    .s_axi_rready       (s_axi_rready),
    // Forwarded Core S_AXI (0x000..0x0FF incl. 0x098 OPENNPU_REG_FIRST_ERR_DIAG)
    .core_s_axi_awaddr  (core_awaddr),
    .core_s_axi_awprot  (core_awprot),
    .core_s_axi_awvalid (core_awvalid),
    .core_s_axi_awready (core_awready),
    .core_s_axi_wdata   (core_wdata),
    .core_s_axi_wstrb   (core_wstrb),
    .core_s_axi_wvalid  (core_wvalid),
    .core_s_axi_wready  (core_wready),
    .core_s_axi_bresp   (core_bresp),
    .core_s_axi_bvalid  (core_bvalid),
    .core_s_axi_bready  (core_bready),
    .core_s_axi_araddr  (core_araddr),
    .core_s_axi_arprot  (core_arprot),
    .core_s_axi_arvalid (core_arvalid),
    .core_s_axi_arready (core_arready),
    .core_s_axi_rdata   (core_rdata),
    .core_s_axi_rresp   (core_rresp),
    .core_s_axi_rvalid  (core_rvalid),
    .core_s_axi_rready  (core_rready),
    // Core-side 32-bit VA Read (6 ports: 0..3 HP, 4..5 HPC)
    .s_araddr           (core_rd_araddr),
    .s_arlen            (core_rd_arlen),
    .s_arvalid          (core_rd_arvalid),
    .s_arready          (core_rd_arready),
    .s_rdata            (core_rd_rdata),
    .s_rresp            (core_rd_rresp),
    .s_rid              (core_rd_rid),
    .s_rlast            (core_rd_rlast),
    .s_rvalid           (core_rd_rvalid),
    .s_rready           (core_rd_rready),
    // Core-side 32-bit VA Write (ports 0..3 active HP; ports 4..5 tied idle)
    .s_awaddr           ({64'd0,  core_wr_awaddr}),
    .s_awlen            ({16'd0,  core_wr_awlen}),
    .s_awvalid          ({2'b00,  core_wr_awvalid}),
    .s_awready          ({unused_hpc_awready, core_wr_awready}),
    .s_wdata            ({256'd0, core_wr_wdata}),
    .s_wstrb            ({32'd0,  core_wr_wstrb}),
    .s_wlast            ({2'b00,  core_wr_wlast}),
    .s_wvalid           ({2'b00,  core_wr_wvalid}),
    .s_wready           ({unused_hpc_wready, core_wr_wready}),
    .s_bresp            ({unused_hpc_bresp,  core_wr_bresp}),
    .s_bid              ({unused_hpc_bid,    core_wr_bid}),
    .s_bvalid           ({unused_hpc_bvalid, core_wr_bvalid}),
    .s_bready           ({2'b11,  core_wr_bready}),
    // External 40-bit PA (MSB=Port 5 HPC1 .. Port 4 HPC0 .. Port 3 HP3 .. LSB=Port 0 HP0)
    .m_araddr           ({hpc1_araddr,  hpc0_araddr,  hp3_araddr,  hp2_araddr,  hp1_araddr,  m_axi_araddr}),
    .m_arlen            ({hpc1_arlen,   hpc0_arlen,   hp3_arlen,   hp2_arlen,   hp1_arlen,   m_axi_arlen}),
    .m_arvalid          ({hpc1_arvalid, hpc0_arvalid, hp3_arvalid, hp2_arvalid, hp1_arvalid, m_axi_arvalid}),
    .m_arready          ({hpc1_arready, hpc0_arready, hp3_arready, hp2_arready, hp1_arready, m_axi_arready}),
    .m_rdata            ({hpc1_rdata,   hpc0_rdata,   hp3_rdata,   hp2_rdata,   hp1_rdata,   m_axi_rdata}),
    .m_rresp            ({hpc1_rresp,   hpc0_rresp,   hp3_rresp,   hp2_rresp,   hp1_rresp,   m_axi_rresp}),
    .m_rid              ({hpc1_rid,     hpc0_rid,     hp3_rid,     hp2_rid,     hp1_rid,     m_axi_rid}),
    .m_rlast            ({hpc1_rlast,   hpc0_rlast,   hp3_rlast,   hp2_rlast,   hp1_rlast,   m_axi_rlast}),
    .m_rvalid           ({hpc1_rvalid,  hpc0_rvalid,  hp3_rvalid,  hp2_rvalid,  hp1_rvalid,  m_axi_rvalid}),
    .m_rready           ({hpc1_rready,  hpc0_rready,  hp3_rready,  hp2_rready,  hp1_rready,  m_axi_rready}),
    .m_awaddr           ({hpc1_awaddr,  hpc0_awaddr,  hp3_awaddr,  hp2_awaddr,  hp1_awaddr,  m_axi_awaddr}),
    .m_awlen            ({hpc1_awlen,   hpc0_awlen,   hp3_awlen,   hp2_awlen,   hp1_awlen,   m_axi_awlen}),
    .m_awvalid          ({hpc1_awvalid, hpc0_awvalid, hp3_awvalid, hp2_awvalid, hp1_awvalid, m_axi_awvalid}),
    .m_awready          ({hpc1_awready, hpc0_awready, hp3_awready, hp2_awready, hp1_awready, m_axi_awready}),
    .m_wdata            ({hpc1_wdata,   hpc0_wdata,   hp3_wdata,   hp2_wdata,   hp1_wdata,   m_axi_wdata}),
    .m_wstrb            ({hpc1_wstrb,   hpc0_wstrb,   hp3_wstrb,   hp2_wstrb,   hp1_wstrb,   m_axi_wstrb}),
    .m_wlast            ({hpc1_wlast,   hpc0_wlast,   hp3_wlast,   hp2_wlast,   hp1_wlast,   m_axi_wlast}),
    .m_wvalid           ({hpc1_wvalid,  hpc0_wvalid,  hp3_wvalid,  hp2_wvalid,  hp1_wvalid,  m_axi_wvalid}),
    .m_wready           ({hpc1_wready,  hpc0_wready,  hp3_wready,  hp2_wready,  hp1_wready,  m_axi_wready}),
    .m_bresp            ({hpc1_bresp,   hpc0_bresp,   hp3_bresp,   hp2_bresp,   hp1_bresp,   m_axi_bresp}),
    .m_bid              ({hpc1_bid,     hpc0_bid,     hp3_bid,     hp2_bid,     hp1_bid,     m_axi_bid}),
    .m_bvalid           ({hpc1_bvalid,  hpc0_bvalid,  hp3_bvalid,  hp2_bvalid,  hp1_bvalid,  m_axi_bvalid}),
    .m_bready           ({hpc1_bready,  hpc0_bready,  hp3_bready,  hp2_bready,  hp1_bready,  m_axi_bready}),
    .mmu_fault_irq      (mmu_fault_irq)
  );

  opennpu_core #(
    .MAX_BURST_BEATS(MAX_BURST_BEATS),
    .STRIP_LEGACY(1),
    .IMEM_DEPTH(256),
    .N_AXI_RD_PORTS(6)
  ) core (
    .clk           (core_clk),
    .mat_clk       (mat_clk),
    .rst_n         (core_resetn),
    .s_axi_awaddr  (core_awaddr),
    .s_axi_araddr  (core_araddr),
    .s_axi_awprot  (core_awprot),
    .s_axi_arprot  (core_arprot),
    .s_axi_awvalid (core_awvalid),
    .s_axi_wvalid  (core_wvalid),
    .s_axi_bready  (core_bready),
    .s_axi_arvalid (core_arvalid),
    .s_axi_rready  (core_rready),
    .s_axi_wdata   (core_wdata),
    .s_axi_wstrb   (core_wstrb),
    .s_axi_awready (core_awready),
    .s_axi_wready  (core_wready),
    .s_axi_arready (core_arready),
    .s_axi_bvalid  (core_bvalid),
    .s_axi_rvalid  (core_rvalid),
    .s_axi_bresp   (core_bresp),
    .s_axi_rresp   (core_rresp),
    .s_axi_rdata   (core_rdata),
    .irq           (core_irq),
    .araddr        (core_rd_araddr),
    .arlen         (core_rd_arlen),
    .arvalid       (core_rd_arvalid),
    .arready       (core_rd_arready),
    .rready        (core_rd_rready),
    .rvalid        (core_rd_rvalid),
    .rlast         (core_rd_rlast),
    .hp_data       (core_rd_rdata),
    .rresp         (core_rd_rresp),
    .rid           (core_rd_rid),
    .awaddr        (core_wr_awaddr),
    .awlen         (core_wr_awlen),
    .awvalid       (core_wr_awvalid),
    .wvalid        (core_wr_wvalid),
    .wlast         (core_wr_wlast),
    .bready        (core_wr_bready),
    .wdata_axi     (core_wr_wdata),
    .wstrb_axi     (core_wr_wstrb),
    .awready       (core_wr_awready),
    .wready        (core_wr_wready),
    .bvalid        (core_wr_bvalid),
    .bresp         (core_wr_bresp),
    .bid           (core_wr_bid)
  );

`ifndef SYNTHESIS
  always @(posedge core_clk) if (core_resetn) begin
    if (core.task_start && u_seg_mmu.any_inflight) begin
      $display("FATAL: opennpu_shell task_start while u_seg_mmu.any_inflight=1!");
      $finish;
    end
  end
`endif

endmodule
