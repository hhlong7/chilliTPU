// mt_core_if.sv - interface between the UVM test and the mt_core DUT (two tenants, M4).
// The test drives on the falling edge; checks sample on the rising edge. Index [t] is the tenant.

package mt_core_geom_pkg;
  localparam int MEM_DEPTH  = 4096;
  localparam int ACC_DEPTH  = 1024;
  localparam int BIAS_DEPTH = 512;
  localparam int DIM_W      = 16;
  localparam int WORK_W     = 32;
  localparam int ADDR_W     = $clog2(MEM_DEPTH);
  localparam int M_W        = $clog2(ACC_DEPTH+1);
endpackage : mt_core_geom_pkg

interface mt_core_if (input logic clk);
  import dnn_pkg::*;
  import mt_core_geom_pkg::*;

  logic rst_n = 0;
  // host buffer ports
  logic [1:0] x_wr_en = '0, w_wr_en = '0, bias_wr_en = '0, y_wr_en = '0, y_rd_en = '0;
  logic [1:0][ADDR_W-1:0] x_wr_addr = '0, w_wr_addr = '0, bias_wr_addr = '0, y_wr_addr = '0, y_rd_addr = '0;
  logic [1:0][ROWS*DATA_W-1:0] x_wr_data = '0;
  logic [1:0][COLS*DATA_W-1:0] w_wr_data = '0, y_wr_data = '0;
  logic [1:0][COLS*BIAS_W-1:0] bias_wr_data = '0;
  logic [1:0] y_rd_valid;
  logic [1:0][COLS*DATA_W-1:0] y_rd_data;
  // layer queues
  logic [1:0] q_push = '0, q_ready;
  logic [1:0][M_W-1:0] q_m = '0;
  logic [1:0][DIM_W-1:0] q_kt = '0, q_nt = '0, q_n = '0;
  logic [1:0][ADDR_W-1:0] q_x_base = '0, q_w_base = '0, q_b_base = '0, q_y_base = '0;
  logic [1:0][SCALE_W-1:0] q_scale = '0;
  logic [1:0][SHIFT_W-1:0] q_shift = '0;
  logic [1:0] q_relu = '0;
  logic [1:0][WORK_W-1:0] q_work = '0;
  // sharing
  logic [1:0] mode = '0, active = '0, hold = '0;
  logic overlap_en = 0;
  logic [1:0][2:0] max_slices = '0;
  logic [1:0] busy;
  logic [1:0][15:0] layers_done;
  logic [2:0] count_a, count_b;
  logic ovf_clr = 0, ovf;

  // passive observation (tb_top)
  logic [1:0] feeding;        // tenant streams X rows
  logic [1:0] swap_overlap;   // w_swap while the tenant's previous pass is still in the array
  logic [1:0] regrant;        // tenant got a new slice count
endinterface : mt_core_if
