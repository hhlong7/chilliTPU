// dnn_core.sv - single-tenant accelerator core: tile_ctrl + datapath.
//
// The host (dnn_top: axil_regs + a buffer adapter) loads X, W and bias into the native
// buffers, writes the layer config, pulses start, waits for done, and reads Y back.
// tile_ctrl walks the (nt, kt) loops and sends the datapath one command per pass;
// the datapath does the work inside each pass. Buffer layout and command contract:
// docs/datapath.md.
//
//   host buffer ports ---------------------(only while busy = 0)-------> datapath buffers
//   start, cfg_* -> tile_ctrl --cmd_valid/ready, cmd_*--> datapath --done--> tile_ctrl
//                       |                                     |
//                    busy, done, cycles                      ovf
//
// Host buffer access is ignored while a layer runs (busy = 1). The datapath alone would
// accept host writes whenever it sits idle between two passes of the same layer, which
// would corrupt X, W, bias or Y mid-layer; gating on busy closes that window.
//
// cycles counts the clock cycles from the accepted start to done (0 for an empty layer)
// and holds until the next start; dnn_top exposes it as the CYCLES register.

module dnn_core
#(
  parameter int ROWS       = dnn_pkg::ROWS,
  parameter int COLS       = dnn_pkg::COLS,
  parameter int LANES      = dnn_pkg::OUT_LANES,
  parameter int MEM_DEPTH  = 4096,   // X, W and Y buffer words
  parameter int ACC_DEPTH  = 1024,   // accumulator rows = largest M per layer
  parameter int BIAS_DEPTH = 512,    // bias buffer words
  parameter int DIM_W      = 16,     // KT, NT, N
  localparam int ADDR_W    = $clog2(MEM_DEPTH > 1 ? MEM_DEPTH : 2),
  localparam int M_W       = $clog2(ACC_DEPTH+1),
  localparam int DATA_W    = dnn_pkg::DATA_W,
  localparam int BIAS_W    = dnn_pkg::BIAS_W
) (
  input  logic clk,
  input  logic rst_n,

  // host buffer access (native words, lane 0 in the low bits), ignored while busy
  input  logic                        x_wr_en,
  input  logic [ADDR_W-1:0]           x_wr_addr,
  input  logic [ROWS*DATA_W-1:0]      x_wr_data,
  input  logic                        w_wr_en,
  input  logic [ADDR_W-1:0]           w_wr_addr,
  input  logic [COLS*DATA_W-1:0]      w_wr_data,
  input  logic                        bias_wr_en,
  input  logic [ADDR_W-1:0]           bias_wr_addr,
  input  logic [COLS*BIAS_W-1:0]      bias_wr_data,
  input  logic                        y_wr_en,
  input  logic [ADDR_W-1:0]           y_wr_addr,
  input  logic [COLS*DATA_W-1:0]      y_wr_data,
  input  logic                        y_rd_en,
  input  logic [ADDR_W-1:0]           y_rd_addr,
  output logic                        y_rd_valid,      // one cycle after y_rd_en
  output logic [COLS*DATA_W-1:0]      y_rd_data,

  // layer config, sampled when start is high and busy is low (see tile_ctrl.sv)
  input  logic                        start,
  input  logic [M_W-1:0]              cfg_m,
  input  logic [DIM_W-1:0]            cfg_kt,
  input  logic [DIM_W-1:0]            cfg_nt,
  input  logic [DIM_W-1:0]            cfg_n,
  input  logic [ADDR_W-1:0]           cfg_x_base,
  input  logic [ADDR_W-1:0]           cfg_w_base,
  input  logic [ADDR_W-1:0]           cfg_b_base,
  input  logic [ADDR_W-1:0]           cfg_y_base,
  input  logic [dnn_pkg::SCALE_W-1:0] cfg_scale,
  input  logic [dnn_pkg::SHIFT_W-1:0] cfg_shift,
  input  logic                        cfg_relu,
  output logic                        busy,
  output logic                        done,
  output logic [31:0]                 cycles,

  // sticky accumulator overflow
  input  logic                        ovf_clr,
  output logic                        ovf
);

  logic host_ok;
  assign host_ok = !busy;

  // tile_ctrl -> datapath command
  logic                        cmd_valid, cmd_ready, dp_done;
  logic [ADDR_W-1:0]           cmd_x_base, cmd_w_base, cmd_bias_addr, cmd_y_base, cmd_y_stride;
  logic [M_W-1:0]              cmd_m;
  logic [$clog2(COLS+1)-1:0]   cmd_n;
  logic                        cmd_first_k, cmd_last_k, cmd_relu;
  logic [dnn_pkg::SCALE_W-1:0] cmd_scale;
  logic [dnn_pkg::SHIFT_W-1:0] cmd_shift;

  tile_ctrl #(
    .ROWS(ROWS), .COLS(COLS), .DIM_W(DIM_W), .ADDR_W(ADDR_W), .ACC_DEPTH(ACC_DEPTH)
  ) u_tile_ctrl (
    .clk, .rst_n,
    .start, .cfg_m, .cfg_kt, .cfg_nt, .cfg_n,
    .cfg_x_base, .cfg_w_base, .cfg_b_base, .cfg_y_base,
    .cfg_scale, .cfg_shift, .cfg_relu,
    .busy, .done,
    .cmd_valid, .cmd_ready,
    .cmd_x_base, .cmd_w_base, .cmd_bias_addr, .cmd_y_base, .cmd_y_stride,
    .cmd_m, .cmd_n, .cmd_first_k, .cmd_last_k,
    .cmd_scale, .cmd_shift, .cmd_relu,
    .dp_done
  );

  datapath #(
    .ROWS(ROWS), .COLS(COLS), .LANES(LANES),
    .MEM_DEPTH(MEM_DEPTH), .ACC_DEPTH(ACC_DEPTH), .BIAS_DEPTH(BIAS_DEPTH)
  ) u_datapath (
    .clk, .rst_n,
    .x_wr_en(host_ok && x_wr_en), .w_wr_en(host_ok && w_wr_en),
    .bias_wr_en(host_ok && bias_wr_en), .y_wr_en(host_ok && y_wr_en),
    .x_wr_addr, .w_wr_addr, .bias_wr_addr, .y_wr_addr,
    .x_wr_data, .w_wr_data, .bias_wr_data, .y_wr_data,
    .y_rd_en(host_ok && y_rd_en), .y_rd_addr, .y_rd_valid, .y_rd_data,
    .cmd_valid, .cmd_ready, .done(dp_done),
    .cmd_x_base, .cmd_w_base, .cmd_bias_addr, .cmd_y_base, .cmd_y_stride,
    .cmd_m, .cmd_n, .cmd_first_k, .cmd_last_k,
    .cmd_scale, .cmd_shift, .cmd_relu,
    .ovf_clr, .ovf
  );

  always_ff @(posedge clk) begin
    if (!rst_n)              cycles <= '0;
    else if (start && !busy) cycles <= '0;
    else if (busy)           cycles <= cycles + 1'b1;
  end

endmodule : dnn_core
