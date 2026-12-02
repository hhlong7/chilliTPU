// tb_top.sv - top of the dnn_core testbench: clock, DUT, interface, run_test().

`include "uvm_macros.svh"

module tb_top;
  timeunit 1ns;
  timeprecision 1ps;

  import uvm_pkg::*;
  import dnn_core_pkg::*;
  import dnn_core_geom_pkg::*;

  logic clk = 0;
  always #5 clk = ~clk;
  dnn_core_if vif(clk);

  dnn_core #(
    .MEM_DEPTH(MEM_DEPTH), .ACC_DEPTH(ACC_DEPTH), .BIAS_DEPTH(BIAS_DEPTH), .DIM_W(DIM_W)
  ) dut (
    .clk, .rst_n(vif.rst_n),
    .x_wr_en(vif.x_wr_en), .x_wr_addr(vif.x_wr_addr), .x_wr_data(vif.x_wr_data),
    .w_wr_en(vif.w_wr_en), .w_wr_addr(vif.w_wr_addr), .w_wr_data(vif.w_wr_data),
    .bias_wr_en(vif.bias_wr_en), .bias_wr_addr(vif.bias_wr_addr), .bias_wr_data(vif.bias_wr_data),
    .y_wr_en(vif.y_wr_en), .y_wr_addr(vif.y_wr_addr), .y_wr_data(vif.y_wr_data),
    .y_rd_en(vif.y_rd_en), .y_rd_addr(vif.y_rd_addr), .y_rd_valid(vif.y_rd_valid), .y_rd_data(vif.y_rd_data),
    .start(vif.start), .cfg_m(vif.cfg_m), .cfg_kt(vif.cfg_kt), .cfg_nt(vif.cfg_nt), .cfg_n(vif.cfg_n),
    .cfg_x_base(vif.cfg_x_base), .cfg_w_base(vif.cfg_w_base),
    .cfg_b_base(vif.cfg_b_base), .cfg_y_base(vif.cfg_y_base),
    .cfg_scale(vif.cfg_scale), .cfg_shift(vif.cfg_shift), .cfg_relu(vif.cfg_relu),
    .busy(vif.busy), .done(vif.done), .cycles(vif.cycles),
    .ovf_clr(vif.ovf_clr), .ovf(vif.ovf)
  );

  assign vif.stalled     = dut.u_datapath.running && !dut.u_datapath.advance;
  assign vif.cmd_handoff = dut.cmd_valid && dut.cmd_ready;

  initial begin
    uvm_config_db#(virtual dnn_core_if)::set(null, "uvm_test_top*", "vif", vif);
    run_test();
  end
endmodule : tb_top
