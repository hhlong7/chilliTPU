// tile_ctrl_if.sv - interface between the UVM env and the tile_ctrl DUT.
// The driver changes inputs on the falling edge; the monitor samples on the rising edge.

interface tile_ctrl_if #(
  parameter int COLS   = dnn_pkg::COLS,
  parameter int DIM_W  = 16,
  parameter int BUF_AW = 12,
  parameter int ACC_AW = 10
) (input logic clk);
  logic              rst_n;
  // layer config + status
  logic              start;
  logic [DIM_W-1:0]  cfg_m, cfg_kt, cfg_nt;
  logic [BUF_AW-1:0] cfg_x_base, cfg_w_base, cfg_b_base, cfg_y_base;
  logic [ACC_AW-1:0] cfg_acc_base;
  logic [COLS-1:0]   cfg_col_mask;
  logic              busy, done;
  // global advance (driven by the env, playing the datapath)
  logic              en;
  // weight side
  logic              w_rd_en;
  logic [BUF_AW-1:0] w_rd_addr;
  logic              w_load, w_swap;
  logic [COLS-1:0]   mul_en;
  // X side + feed tag
  logic              x_rd_en;
  logic [BUF_AW-1:0] x_rd_addr;
  logic              feed_valid, feed_first, feed_last;
  logic [ACC_AW-1:0] feed_acc_addr;
  logic [BUF_AW-1:0] feed_b_addr, feed_y_addr;
  // output side (driven by the env)
  logic              y_row_done;
endinterface : tile_ctrl_if
