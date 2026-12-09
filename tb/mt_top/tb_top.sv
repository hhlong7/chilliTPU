// tb_top.sv - mt_top testbench: all three bitstream variants in one build.
//
// Each variant (0 M2, 1 paper, 2 ours) is its own mt_top. Only the variant under test gets a
// clock, so the other two cost nothing; the test class sets `sel`.

`include "uvm_macros.svh"

module tb_top;
  timeunit 1ns;
  timeprecision 1ps;
  import uvm_pkg::*;
  import mt_top_pkg::*;

  logic clk = 0;
  always #5 clk = ~clk;
  int unsigned sel = 3;                       // set by the test; 3 = no variant clocked yet
  // The variant under test toggles with clk; the others stay 0. Separate scalars, not bits of one
  // vector: Verilator does not wake interface tasks on a clock wired to a vector bit.
  logic clk0 = 0, clk1 = 0, clk2 = 0;
  always @(clk) begin
    clk0 = (sel == 0) && clk;
    clk1 = (sel == 1) && clk;
    clk2 = (sel == 2) && clk;
  end

  // One AXI-Lite master for all three: Verilator shares interface-task code between instances,
  // so tasks of a second axil_if instance wait on the first instance's clock. Inputs go to every
  // DUT (only the clocked one acts); the selected DUT's outputs drive the bus.
  axil_if bus(clk);
  logic [2:0] awready, wready, bvalid, arready, rvalid;
  logic [1:0] bresp [3], rresp [3];
  logic [31:0] rdata [3];
  assign bus.awready = awready[sel % 3];
  assign bus.wready  = wready[sel % 3];
  assign bus.bvalid  = bvalid[sel % 3];
  assign bus.bresp   = bresp[sel % 3];
  assign bus.arready = arready[sel % 3];
  assign bus.rvalid  = rvalid[sel % 3];
  assign bus.rresp   = rresp[sel % 3];
  assign bus.rdata   = rdata[sel % 3];

  `define MT_TOP_DUT(V) \
    mt_top #(.VARIANT(V)) dut``V ( \
      .clk(clk``V), .rst_n(bus.rst_n), \
      .s_axi_awaddr(bus.awaddr), .s_axi_awvalid(bus.awvalid), .s_axi_awready(awready[V]), \
      .s_axi_wdata(bus.wdata), .s_axi_wstrb(bus.wstrb), .s_axi_wvalid(bus.wvalid), .s_axi_wready(wready[V]), \
      .s_axi_bresp(bresp[V]), .s_axi_bvalid(bvalid[V]), .s_axi_bready(bus.bready), \
      .s_axi_araddr(bus.araddr), .s_axi_arvalid(bus.arvalid), .s_axi_arready(arready[V]), \
      .s_axi_rdata(rdata[V]), .s_axi_rresp(rresp[V]), .s_axi_rvalid(rvalid[V]), .s_axi_rready(bus.rready));

  `MT_TOP_DUT(0)
  `MT_TOP_DUT(1)
  `MT_TOP_DUT(2)

  // ---------------------------------------------------------------- assertions on the run control
  // mt variants: both tenants of a run get `active` on the same edge (one START, one clock).
  a_same_start_1: assert property (@(posedge clk1) disable iff (!bus.rst_n)
    $rose(dut1.g_mt.u_core.active[0]) && dut1.enable[1] |-> $rose(dut1.g_mt.u_core.active[1]));
  a_same_start_2: assert property (@(posedge clk2) disable iff (!bus.rst_n)
    $rose(dut2.g_mt.u_core.active[0]) && dut2.enable[1] |-> $rose(dut2.g_mt.u_core.active[1]));
  // The paper build never runs two X streams at once and never overlaps weight loads.
  a_paper_mode: assert property (@(posedge clk1) disable iff (!bus.rst_n)
    dut1.g_mt.u_core.mode == 2'd1 && !dut1.g_mt.u_core.overlap_en);
  // M2: tenant B's buffers do not exist, so its buffer commands never reach the core.
  a_m2_no_b: assert property (@(posedge clk0) disable iff (!bus.rst_n)
    !(dut0.x_we[1] || dut0.w_we[1] || dut0.b_we[1] || dut0.y_we[1] || dut0.y_re[1]));

  initial begin
    uvm_config_db#(virtual axil_if)::set(null, "uvm_test_top*", "bus", bus);
    run_test();
  end
endmodule : tb_top
