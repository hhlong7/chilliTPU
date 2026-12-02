module tb_top;
  timeunit 1ns;
  timeprecision 1ps;

  import uvm_pkg::*;
  import datapath_pkg::*;
  import datapath_geom_pkg::*;

  logic clk = 0;
  always #5 clk = ~clk;
  datapath_if vif(clk);

  datapath #(.MEM_DEPTH(MEM_DEPTH), .ACC_DEPTH(ACC_DEPTH)) dut (
    .clk, .rst_n(vif.rst_n),
    .x_wr_en(vif.x_wr_en), .w_wr_en(vif.w_wr_en), .bias_wr_en(vif.bias_wr_en), .y_wr_en(vif.y_wr_en),
    .x_wr_addr(vif.x_wr_addr), .w_wr_addr(vif.w_wr_addr),
    .bias_wr_addr(vif.bias_wr_addr), .y_wr_addr(vif.y_wr_addr),
    .x_wr_data(vif.x_wr_data), .w_wr_data(vif.w_wr_data),
    .bias_wr_data(vif.bias_wr_data), .y_wr_data(vif.y_wr_data),
    .y_rd_en(vif.y_rd_en), .y_rd_addr(vif.y_rd_addr),
    .y_rd_valid(vif.y_rd_valid), .y_rd_data(vif.y_rd_data),
    .cmd_valid(vif.cmd_valid), .cmd_ready(vif.cmd_ready), .done(vif.done),
    .cmd_x_base(vif.cmd_x_base), .cmd_w_base(vif.cmd_w_base),
    .cmd_bias_addr(vif.cmd_bias_addr), .cmd_y_base(vif.cmd_y_base),
    .cmd_y_stride(vif.cmd_y_stride), .cmd_m(vif.cmd_m), .cmd_n(vif.cmd_n),
    .cmd_first_k(vif.cmd_first_k), .cmd_last_k(vif.cmd_last_k),
    .cmd_scale(vif.cmd_scale), .cmd_shift(vif.cmd_shift), .cmd_relu(vif.cmd_relu),
    .ovf_clr(vif.ovf_clr), .ovf(vif.ovf)
  );

  assign vif.acc_retire = dut.acc_out_valid && dut.acc_out_ready;
  assign vif.acc_row = dut.acc_out_row;
  assign vif.acc_data = dut.acc_output;
  assign vif.y_store = dut.store_row;
  assign vif.stored_addr = dut.y_store_addr;
  assign vif.stalled = dut.running && !dut.advance;

  initial begin
    uvm_config_db#(virtual datapath_if)::set(null, "uvm_test_top*", "vif", vif);
    run_test();
  end
endmodule : tb_top
