// dnn_core_if.sv - interface between the UVM test and the dnn_core DUT.
// The test drives on the falling edge; checks sample on the rising edge.

// Geometry shared by the interface, the package and tb_top (RTL defaults).
package dnn_core_geom_pkg;
  localparam int MEM_DEPTH  = 4096;
  localparam int ACC_DEPTH  = 1024;
  localparam int BIAS_DEPTH = 512;
  localparam int DIM_W      = 16;
  localparam int ADDR_W     = $clog2(MEM_DEPTH);
  localparam int M_W        = $clog2(ACC_DEPTH+1);
endpackage : dnn_core_geom_pkg

interface dnn_core_if (input logic clk);
  import dnn_pkg::*;
  import dnn_core_geom_pkg::*;

  logic rst_n = 0;
  // host buffer ports
  logic x_wr_en = 0, w_wr_en = 0, bias_wr_en = 0, y_wr_en = 0, y_rd_en = 0;
  logic [ADDR_W-1:0] x_wr_addr = '0, w_wr_addr = '0, bias_wr_addr = '0, y_wr_addr = '0, y_rd_addr = '0;
  logic [ROWS*DATA_W-1:0] x_wr_data = '0;
  logic [COLS*DATA_W-1:0] w_wr_data = '0, y_wr_data = '0;
  logic [COLS*BIAS_W-1:0] bias_wr_data = '0;
  logic y_rd_valid;
  logic [COLS*DATA_W-1:0] y_rd_data;
  // layer config + status
  logic start = 0;
  logic [M_W-1:0] cfg_m = '0;
  logic [DIM_W-1:0] cfg_kt = '0, cfg_nt = '0, cfg_n = '0;
  logic [ADDR_W-1:0] cfg_x_base = '0, cfg_w_base = '0, cfg_b_base = '0, cfg_y_base = '0;
  logic [SCALE_W-1:0] cfg_scale = '0;
  logic [SHIFT_W-1:0] cfg_shift = '0;
  logic cfg_relu = 0;
  logic busy, done;
  logic [31:0] cycles;
  logic ovf_clr = 0, ovf;

  // passive observation
  logic stalled;      // datapath pipeline frozen by accumulator backpressure
  logic cmd_handoff;  // tile_ctrl -> datapath command accepted
endinterface : dnn_core_if
