interface datapath_if (input logic clk);
  import dnn_pkg::*;
  // A smaller memory geometry suffices for the generated layer fixtures.
  localparam int MEM_DEPTH = 4096;
  localparam int ACC_DEPTH = 256;
  localparam int ADDR_W = $clog2(MEM_DEPTH);
  localparam int M_W = $clog2(ACC_DEPTH+1);
  localparam int N_W = $clog2(COLS+1);
  localparam int ROW_ADDR_W = $clog2(ACC_DEPTH);

  logic rst_n = 0;
  logic x_wr_en = 0, w_wr_en = 0, bias_wr_en = 0, y_wr_en = 0;
  logic [ADDR_W-1:0] x_wr_addr, w_wr_addr, bias_wr_addr, y_wr_addr;
  logic [ROWS*DATA_W-1:0] x_wr_data;
  logic [COLS*DATA_W-1:0] w_wr_data, y_wr_data;
  logic [COLS*BIAS_W-1:0] bias_wr_data;
  logic y_rd_en = 0, y_rd_valid;
  logic [ADDR_W-1:0] y_rd_addr;
  logic [COLS*DATA_W-1:0] y_rd_data;
  logic cmd_valid = 0, cmd_ready, done;
  logic [ADDR_W-1:0] cmd_x_base, cmd_w_base, cmd_bias_addr, cmd_y_base, cmd_y_stride;
  logic [M_W-1:0] cmd_m;
  logic [N_W-1:0] cmd_n;
  logic cmd_first_k, cmd_last_k, cmd_relu;
  logic [SCALE_W-1:0] cmd_scale;
  logic [SHIFT_W-1:0] cmd_shift;
  logic ovf_clr = 0, ovf;

  // Passive observation of the integrated handshakes.
  logic acc_retire, y_store, stalled;
  logic [ROW_ADDR_W-1:0] acc_row;
  acc_t acc_data [COLS];
  logic [ADDR_W-1:0] stored_addr;
endinterface : datapath_if
