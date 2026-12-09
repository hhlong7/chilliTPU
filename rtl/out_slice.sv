// out_slice.sv - the back end of one array slice (M4): deskew, accumulate, requantize, write Y.
//
// One out_slice sits under each slice of SC (= SLICE_COLS) array columns. It is the M2 back end
// (deskew_buf + accum_mem + out_stage) cut to the slice width, with SC output lanes, so a finished
// row leaves in one beat and the output stage never stalls the array.
//
//   array columns of this slice --psum--> deskew_buf(SC) --> accum_mem(SC) --> out_stage(SC) --> Y write
//                       tag (valid, first, last, row, sid) --^
//
// Timing (docs/m4-design.md 3.2): the owner tenant keeps one tag shift register for its rows. A
// slice at position p of the partition takes the tag 16 + 3p advances after the row was fed, which
// is the advance where the slice's deskewed sums for that row arrive here. `en` is the owner's
// advance, so the deskew registers move exactly with the slice's PEs.
//
// Settings table: everything that belongs to one N tile of one tenant (bias, Y address, output
// count, scale/shift/relu, which Y bank, which tenant) is written once into entry `sid` before
// the tile's last pass arrives. Each row carries its sid, so rows of two tiles can be in flight
// at once (weight-load overlap) and each still uses its own settings. tenant_ctrl never reuses
// a sid before every Y row of the old tile is written.
//
// Y address: the rows of one last-K pass leave in order 0..M-1, so row 0 starts at y_base and
// each next row adds y_stride (no multiplier). Lanes at or beyond the tile's real outputs
// (lane >= nvalid) are written as 0, like the M2 datapath.
//
// Rules: synthesizable only, no initial blocks or delays, synchronous active-low reset.

module out_slice
#(
  parameter int SC        = 3,                    // columns (and output lanes) in this slice
  parameter int ACC_DEPTH = 1024,                 // accumulator rows = largest M
  parameter int ADDR_W    = 12,                   // Y buffer address width
  parameter int NSID      = 4,                    // settings entries
  localparam int ROW_AW   = $clog2(ACC_DEPTH > 1 ? ACC_DEPTH : 2),
  localparam int SID_W    = $clog2(NSID > 1 ? NSID : 2),
  localparam int NV_W     = $clog2(SC + 1),
  localparam int DATA_W   = dnn_pkg::DATA_W,
  localparam int ACC_W    = dnn_pkg::ACC_W,
  localparam int BIAS_W   = dnn_pkg::BIAS_W
) (
  input  logic clk,
  input  logic rst_n,
  input  logic en,                                       // owner tenant's advance

  // bottom of this slice's array columns
  input  dnn_pkg::psum_t psum_in [SC],

  // tag of the row whose deskewed sums arrive on this advance
  input  logic              tag_valid,
  input  logic              tag_first,
  input  logic              tag_last,
  input  logic [ROW_AW-1:0] tag_row,
  input  logic [SID_W-1:0]  tag_sid,
  output logic              acc_ready,                   // accumulator can take a row this cycle

  // settings entry write (one N tile)
  input  logic                        cfg_we,
  input  logic [SID_W-1:0]            cfg_sid,
  input  logic                        cfg_tenant,
  input  logic [1:0]                  cfg_bank,
  input  logic [NV_W-1:0]             cfg_nvalid,
  input  logic [ADDR_W-1:0]           cfg_y_base,
  input  logic [ADDR_W-1:0]           cfg_y_stride,
  input  logic [dnn_pkg::SCALE_W-1:0] cfg_scale,
  input  logic [dnn_pkg::SHIFT_W-1:0] cfg_shift,
  input  logic                        cfg_relu,
  input  logic [SC*BIAS_W-1:0]        cfg_bias,

  // one finished output group per write: SC INT8 values
  output logic                 y_wr_en,
  output logic                 y_wr_tenant,
  output logic [1:0]           y_wr_bank,
  output logic [SID_W-1:0]     y_wr_sid,
  output logic [ADDR_W-1:0]    y_wr_addr,
  output logic [SC*DATA_W-1:0] y_wr_data,

  input  logic ovf_clr,
  output logic ovf
);

  typedef struct packed {
    logic                        tenant;
    logic [1:0]                  bank;
    logic [NV_W-1:0]             nvalid;
    logic [ADDR_W-1:0]           y_base;
    logic [ADDR_W-1:0]           y_stride;
    logic [dnn_pkg::SCALE_W-1:0] scale;
    logic [dnn_pkg::SHIFT_W-1:0] shift;
    logic                        relu;
    logic [SC*BIAS_W-1:0]        bias;
  } entry_t;

  entry_t table_q [NSID];

  // No reset: an entry is only read through a sid that cfg wrote first. Without the reset the
  // table can be LUT-RAM instead of flip-flops plus a wide mux.
  always_ff @(posedge clk)
    if (cfg_we) table_q[cfg_sid] <= '{cfg_tenant, cfg_bank, cfg_nvalid, cfg_y_base, cfg_y_stride,
                                      cfg_scale, cfg_shift, cfg_relu, cfg_bias};

  // ---------------------------------------------------------------- deskew + accumulate
  dnn_pkg::psum_t aligned [SC];
  dnn_pkg::acc_t  acc_in [SC], acc_out [SC];
  logic unused_deskew_ready, unused_deskew_valid;
  logic acc_in_valid, acc_out_valid, acc_out_ready;
  logic [ROW_AW-1:0] acc_out_row;

  deskew_buf #(.COLS(SC)) u_deskew (
    .clk, .rst_n, .advance(en), .in_valid(1'b1), .in_ready(unused_deskew_ready),
    .in_data(psum_in), .out_valid(unused_deskew_valid), .out_data(aligned)
  );

  for (genvar c = 0; c < SC; c++) begin : g_acc_in
    assign acc_in[c] = dnn_pkg::acc_t'(aligned[c]);
  end

  // A row enters the accumulator only on the advance that moves it out of the tag pipeline.
  assign acc_in_valid = tag_valid && en;

  accum_mem #(.COLS(SC), .DEPTH(ACC_DEPTH)) u_acc (
    .clk, .rst_n, .in_valid(acc_in_valid), .in_ready(acc_ready),
    .in_addr(tag_row), .in_first(tag_first), .in_last(tag_last), .in_data(acc_in),
    .out_valid(acc_out_valid), .out_ready(acc_out_ready), .out_addr(acc_out_row),
    .out_data(acc_out), .ovf_clr, .ovf
  );

  // sid of each finished row inside accum_mem (it keeps rows in order; at most 2 inside)
  logic [SID_W-1:0] sid_fifo [4];
  logic [1:0] sid_wp, sid_rp;
  logic sid_push, sid_pop;
  assign sid_push = acc_in_valid && acc_ready && tag_last;
  assign sid_pop  = acc_out_valid && acc_out_ready;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      sid_wp <= '0;
      sid_rp <= '0;
    end else begin
      if (sid_push) begin
        sid_fifo[sid_wp] <= tag_sid;
        sid_wp <= sid_wp + 1'b1;
      end
      if (sid_pop) sid_rp <= sid_rp + 1'b1;
    end
  end

  // ---------------------------------------------------------------- requantize
  entry_t acc_entry;
  logic [SID_W-1:0] acc_sid;
  logic [SC-1:0][ACC_W-1:0]  lane_acc;
  logic [SC-1:0][BIAS_W-1:0] lane_bias;
  logic [SC-1:0]             lane_keep, out_keep;
  logic [SC-1:0][DATA_W-1:0] out_data;
  logic os_out_valid;

  assign acc_sid   = sid_fifo[sid_rp];
  assign acc_entry = table_q[acc_sid];

  for (genvar l = 0; l < SC; l++) begin : g_lane
    assign lane_acc[l]  = acc_out[l];
    assign lane_bias[l] = acc_entry.bias[l*BIAS_W +: BIAS_W];
    assign lane_keep[l] = (NV_W'(l) < acc_entry.nvalid);
  end

  out_stage #(.LANES(SC)) u_out (
    .clk, .rst_n, .scale(acc_entry.scale), .shift(acc_entry.shift), .relu(acc_entry.relu),
    .in_valid(acc_out_valid), .in_ready(acc_out_ready),
    .in_acc(lane_acc), .in_bias(lane_bias), .in_keep(lane_keep),
    .out_valid(os_out_valid), .out_ready(1'b1), .out_data(out_data), .out_keep(out_keep)
  );

  // sid and row of each beat inside out_stage (3 stages, in order)
  logic [SID_W-1:0]  os_sid [4];
  logic [ROW_AW-1:0] os_row [4];
  logic [1:0] os_wp, os_rp;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      os_wp <= '0;
      os_rp <= '0;
    end else begin
      if (sid_pop) begin
        os_sid[os_wp] <= acc_sid;
        os_row[os_wp] <= acc_out_row;
        os_wp <= os_wp + 1'b1;
      end
      if (os_out_valid) os_rp <= os_rp + 1'b1;
    end
  end

  // ---------------------------------------------------------------- Y write
  entry_t y_entry;
  logic [ADDR_W-1:0] prev_addr;
  assign y_entry = table_q[os_sid[os_rp]];

  assign y_wr_en     = os_out_valid;
  assign y_wr_tenant = y_entry.tenant;
  assign y_wr_bank   = y_entry.bank;
  assign y_wr_sid    = os_sid[os_rp];
  assign y_wr_addr   = (os_row[os_rp] == '0) ? y_entry.y_base : prev_addr + y_entry.y_stride;

  for (genvar l = 0; l < SC; l++) begin : g_ydata
    assign y_wr_data[l*DATA_W +: DATA_W] = out_keep[l] ? out_data[l] : '0;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) prev_addr <= '0;
    else if (os_out_valid) prev_addr <= y_wr_addr;
  end

endmodule : out_slice
