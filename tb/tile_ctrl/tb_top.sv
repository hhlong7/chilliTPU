// tb_top.sv - top of the tile_ctrl UVM testbench: clock, reset, DUT, interface, SVA, run_test().

`include "uvm_macros.svh"

module tb_top;
  import uvm_pkg::*;
  import tile_ctrl_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  tile_ctrl_if #(.COLS(COLS), .DIM_W(DIM_W), .BUF_AW(BUF_AW), .ACC_AW(ACC_AW)) vif (clk);

  tile_ctrl #(.ROWS(ROWS), .COLS(COLS), .DIM_W(DIM_W), .BUF_AW(BUF_AW), .ACC_AW(ACC_AW)) dut (
    .clk           (clk),
    .rst_n         (vif.rst_n),
    .start         (vif.start),
    .cfg_m         (vif.cfg_m),
    .cfg_kt        (vif.cfg_kt),
    .cfg_nt        (vif.cfg_nt),
    .cfg_x_base    (vif.cfg_x_base),
    .cfg_w_base    (vif.cfg_w_base),
    .cfg_b_base    (vif.cfg_b_base),
    .cfg_y_base    (vif.cfg_y_base),
    .cfg_acc_base  (vif.cfg_acc_base),
    .cfg_col_mask  (vif.cfg_col_mask),
    .busy          (vif.busy),
    .done          (vif.done),
    .en            (vif.en),
    .w_rd_en       (vif.w_rd_en),
    .w_rd_addr     (vif.w_rd_addr),
    .w_load        (vif.w_load),
    .w_swap        (vif.w_swap),
    .mul_en        (vif.mul_en),
    .x_rd_en       (vif.x_rd_en),
    .x_rd_addr     (vif.x_rd_addr),
    .feed_valid    (vif.feed_valid),
    .feed_first    (vif.feed_first),
    .feed_last     (vif.feed_last),
    .feed_acc_addr (vif.feed_acc_addr),
    .feed_b_addr   (vif.feed_b_addr),
    .feed_y_addr   (vif.feed_y_addr),
    .y_row_done    (vif.y_row_done)
  );

  bind tile_ctrl tile_ctrl_sva #(.COLS(COLS), .BUF_AW(BUF_AW), .ACC_AW(ACC_AW), .DRAIN_W(DRAIN_W)) u_sva (.*);

  // Reset is released on a falling edge so it never races the DUT's rising edge.
  initial begin
    vif.rst_n = 1'b0;
    repeat (3) @(negedge clk);
    vif.rst_n = 1'b1;
  end

  initial begin
    uvm_config_db#(virtual tile_ctrl_if #(COLS, DIM_W, BUF_AW, ACC_AW))::set(null, "*", "vif", vif);
    run_test();
  end
endmodule : tb_top
