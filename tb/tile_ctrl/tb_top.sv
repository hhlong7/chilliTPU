// tb_top.sv - top of the tile_ctrl UVM testbench: clock, reset, DUT, interface, SVA, run_test().

`include "uvm_macros.svh"

module tb_top;
  import uvm_pkg::*;
  import tile_ctrl_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  tile_ctrl_if #(.DIM_W(DIM_W), .ADDR_W(ADDR_W), .ACC_DEPTH(ACC_DEPTH), .COLS(COLS)) vif (clk);

  tile_ctrl #(.ROWS(ROWS), .COLS(COLS), .DIM_W(DIM_W), .ADDR_W(ADDR_W), .ACC_DEPTH(ACC_DEPTH)) dut (
    .clk           (clk),
    .rst_n         (vif.rst_n),
    .start         (vif.start),
    .cfg_m         (vif.cfg_m),
    .cfg_kt        (vif.cfg_kt),
    .cfg_nt        (vif.cfg_nt),
    .cfg_n         (vif.cfg_n),
    .cfg_x_base    (vif.cfg_x_base),
    .cfg_w_base    (vif.cfg_w_base),
    .cfg_b_base    (vif.cfg_b_base),
    .cfg_y_base    (vif.cfg_y_base),
    .cfg_scale     (vif.cfg_scale),
    .cfg_shift     (vif.cfg_shift),
    .cfg_relu      (vif.cfg_relu),
    .busy          (vif.busy),
    .done          (vif.done),
    .cmd_valid     (vif.cmd_valid),
    .cmd_ready     (vif.cmd_ready),
    .cmd_x_base    (vif.cmd_x_base),
    .cmd_w_base    (vif.cmd_w_base),
    .cmd_bias_addr (vif.cmd_bias_addr),
    .cmd_y_base    (vif.cmd_y_base),
    .cmd_y_stride  (vif.cmd_y_stride),
    .cmd_m         (vif.cmd_m),
    .cmd_n         (vif.cmd_n),
    .cmd_first_k   (vif.cmd_first_k),
    .cmd_last_k    (vif.cmd_last_k),
    .cmd_scale     (vif.cmd_scale),
    .cmd_shift     (vif.cmd_shift),
    .cmd_relu      (vif.cmd_relu),
    .dp_done       (vif.dp_done)
  );

  bind tile_ctrl tile_ctrl_sva #(.COLS(COLS), .ADDR_W(ADDR_W), .M_W(M_W), .N_W(N_W)) u_sva (.*);

  // Reset is released on a falling edge so it never races the DUT's rising edge.
  initial begin
    vif.rst_n = 1'b0;
    repeat (3) @(negedge clk);
    vif.rst_n = 1'b1;
  end

  initial begin
    uvm_config_db#(vif_t)::set(null, "*", "vif", vif);
    run_test();
  end
endmodule : tb_top
