// tile_ctrl_if.sv - interface between the UVM env and the tile_ctrl DUT.
// The driver changes inputs on the falling edge; the monitor samples on the rising edge.

interface tile_ctrl_if #(
  parameter int DIM_W     = 16,
  parameter int ADDR_W    = 12,
  parameter int ACC_DEPTH = 1024,
  parameter int COLS      = dnn_pkg::COLS,
  localparam int M_W      = $clog2(ACC_DEPTH+1),
  localparam int N_W      = $clog2(COLS+1)
) (input logic clk);
  logic                        rst_n;
  // layer config + status
  logic                        start;
  logic [M_W-1:0]              cfg_m;
  logic [DIM_W-1:0]            cfg_kt, cfg_nt, cfg_n;
  logic [ADDR_W-1:0]           cfg_x_base, cfg_w_base, cfg_b_base, cfg_y_base;
  logic [dnn_pkg::SCALE_W-1:0] cfg_scale;
  logic [dnn_pkg::SHIFT_W-1:0] cfg_shift;
  logic                        cfg_relu;
  logic                        busy, done;
  // command port (cmd_ready and dp_done are driven by the env, playing the datapath)
  logic                        cmd_valid, cmd_ready;
  logic [ADDR_W-1:0]           cmd_x_base, cmd_w_base, cmd_bias_addr, cmd_y_base, cmd_y_stride;
  logic [M_W-1:0]              cmd_m;
  logic [N_W-1:0]              cmd_n;
  logic                        cmd_first_k, cmd_last_k;
  logic [dnn_pkg::SCALE_W-1:0] cmd_scale;
  logic [dnn_pkg::SHIFT_W-1:0] cmd_shift;
  logic                        cmd_relu;
  logic                        dp_done;
endinterface : tile_ctrl_if
