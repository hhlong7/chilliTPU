// mt_core.sv - two tenants on one 12x12 array (M4). docs/m4-design.md.
//
// The array is cut into 4 slices of 3 columns. Tenant A grows from the left, tenant B from the
// right; part_ctrl decides how many slices each one owns. Each tenant has its own buffers, skew
// and controller; each slice has its own back end (out_slice). dnn_core (M2/M3) is untouched.
//
//   tenant A: queue, tenant_ctrl, X / W x4 / bias x4 / Y x4 banks, skew --A feed--+
//   tenant B: the same                                                --B feed--+ |
//                                                                               v v
//              +---------+     +---------+     +---------+     +---------+
//   A feed --->| slice 0 |---->| slice 1 |---->| slice 2 |---->| slice 3 |    systolic_array
//              +---------+ mux +---------+ mux +---------+ mux +---------+    (SLICE_COLS = 3)
//              out_slice 0     out_slice 1     out_slice 2     out_slice 3 --> owner's Y banks
//
// Per slice, the owner decides en, w_load, w_swap, the W data (bank rotated to the slice's group),
// the tag of each arriving row, and the settings entry. A free slice is frozen (en = 0).
// The B feed enters at B's first slice (feed_b); every other slice continues from its left.
//
// Buffers keep the M2 layout (docs/datapath.md): X words of ROWS lanes, W / bias / Y words of 12
// lanes. W, bias and Y are split into 4 banks of 3 lanes with their own addresses, so a tile of
// any width can read groups from two neighbouring words in one cycle (docs/m4-design.md 3.4).
// The host sees whole 12-lane words. Host access to a tenant's buffers works only while that
// tenant is not busy. Output groups past ceil(N/3) in the last word are not written.
//
// Rules: synthesizable only, no initial blocks or delays, synchronous active-low reset.

module mt_core
#(
  parameter int ROWS       = dnn_pkg::ROWS,
  parameter int COLS       = dnn_pkg::COLS,
  parameter int MEM_DEPTH  = 4096,
  parameter int ACC_DEPTH  = 1024,
  parameter int BIAS_DEPTH = 512,
  parameter int DIM_W      = 16,
  parameter int WORK_W     = 32,
  localparam int SC        = 3,
  localparam int SLICES    = COLS / SC,
  localparam int ADDR_W    = $clog2(MEM_DEPTH > 1 ? MEM_DEPTH : 2),
  localparam int BIAS_AW   = $clog2(BIAS_DEPTH > 1 ? BIAS_DEPTH : 2),
  localparam int M_W       = $clog2(ACC_DEPTH+1),
  localparam int DATA_W    = dnn_pkg::DATA_W,
  localparam int BIAS_W    = dnn_pkg::BIAS_W
) (
  input  logic clk,
  input  logic rst_n,

  // host buffer access, per tenant (native words, lane 0 in the low bits), ignored while busy
  input  logic [1:0]                         x_wr_en,
  input  logic [1:0][ADDR_W-1:0]             x_wr_addr,
  input  logic [1:0][ROWS*DATA_W-1:0]        x_wr_data,
  input  logic [1:0]                         w_wr_en,
  input  logic [1:0][ADDR_W-1:0]             w_wr_addr,
  input  logic [1:0][COLS*DATA_W-1:0]        w_wr_data,
  input  logic [1:0]                         bias_wr_en,
  input  logic [1:0][ADDR_W-1:0]             bias_wr_addr,
  input  logic [1:0][COLS*BIAS_W-1:0]        bias_wr_data,
  input  logic [1:0]                         y_wr_en,
  input  logic [1:0][ADDR_W-1:0]             y_wr_addr,
  input  logic [1:0][COLS*DATA_W-1:0]        y_wr_data,
  input  logic [1:0]                         y_rd_en,
  input  logic [1:0][ADDR_W-1:0]             y_rd_addr,
  output logic [1:0]                         y_rd_valid,
  output logic [1:0][COLS*DATA_W-1:0]        y_rd_data,

  // layer queues
  input  logic [1:0]                         q_push,
  output logic [1:0]                         q_ready,
  input  logic [1:0][M_W-1:0]                q_m,
  input  logic [1:0][DIM_W-1:0]              q_kt,
  input  logic [1:0][DIM_W-1:0]              q_nt,
  input  logic [1:0][DIM_W-1:0]              q_n,
  input  logic [1:0][ADDR_W-1:0]             q_x_base,
  input  logic [1:0][ADDR_W-1:0]             q_w_base,
  input  logic [1:0][ADDR_W-1:0]             q_b_base,
  input  logic [1:0][ADDR_W-1:0]             q_y_base,
  input  logic [1:0][dnn_pkg::SCALE_W-1:0]   q_scale,
  input  logic [1:0][dnn_pkg::SHIFT_W-1:0]   q_shift,
  input  logic [1:0]                         q_relu,
  input  logic [1:0][WORK_W-1:0]             q_work,

  // sharing
  input  logic [1:0]                         mode,         // 0 seq, 1 paper, 2 equal, 3 dynamic
  input  logic [1:0]                         active,
  input  logic                               overlap_en,
  input  logic [1:0][2:0]                    max_slices,   // 0 = no limit
  input  logic [1:0]                         hold,         // test: freeze a tenant's advance

  output logic [1:0]                         busy,
  output logic [1:0][15:0]                   layers_done,
  output logic [2:0]                         count_a,
  output logic [2:0]                         count_b,

  input  logic                               ovf_clr,
  output logic                               ovf
);

  if (COLS != 12 || ROWS < 1) begin : g_geometry
    $error("mt_core: M4 is built for 4 slices of 3 columns (COLS = 12)");
  end

  localparam int ROW_AW = $clog2(ACC_DEPTH > 1 ? ACC_DEPTH : 2);
  localparam int SID_W  = 2;
  localparam int NV_W   = $clog2(SC + 1);

  // ---------------------------------------------------------------- tenant signals
  logic [1:0]                        adv, slices_ready, w_load_t, w_swap_t, feed_valid;
  logic [1:0][1:0]                   w_rot;
  logic [1:0]                        x_rd_en;
  logic [1:0][ADDR_W-1:0]            x_rd_addr;
  logic [1:0][SLICES-1:0]            w_rd_en, b_rd_en;
  logic [1:0][SLICES-1:0][ADDR_W-1:0]  w_rd_addr;
  logic [1:0][SLICES-1:0][BIAS_AW-1:0] b_rd_addr;
  logic [1:0][SLICES-1:0]            tap_valid, tap_first, tap_last;
  logic [1:0][SLICES-1:0][ROW_AW-1:0] tap_row;
  logic [1:0][SLICES-1:0][SID_W-1:0]  tap_sid;
  logic [1:0]                        cfg_we;
  logic [1:0][SLICES-1:0]            cfg_pos_we;
  logic [1:0][SID_W-1:0]             cfg_sid;
  logic [1:0][1:0]                   cfg_rot;
  logic [1:0][SLICES-1:0][NV_W-1:0]  cfg_nvalid;
  logic [1:0][SLICES-1:0][ADDR_W-1:0] cfg_y_base;
  logic [1:0][ADDR_W-1:0]            cfg_y_stride;
  logic [1:0][dnn_pkg::SCALE_W-1:0]  cfg_scale;
  logic [1:0][dnn_pkg::SHIFT_W-1:0]  cfg_shift;
  logic [1:0]                        cfg_relu;
  logic [1:0][SLICES-1:0]            y_ev;
  logic [1:0][SLICES-1:0][SID_W-1:0] y_ev_sid;
  logic [1:0][2:0]                   cap, grant_count;
  logic [1:0]                        req, rel, grant_valid, grant_keep, feed_req, feeding, feed_ok;
  logic [1:0][WORK_W-1:0]            work;
  logic [1:0][2:0]                   held;

  // buffer read data
  logic [1:0][ROWS*DATA_W-1:0]       x_word;
  logic [1:0][SLICES-1:0][SC*DATA_W-1:0] w_bank_data;
  logic [1:0][SLICES-1:0][SC*BIAS_W-1:0] b_bank_data;

  // slice back-end outputs (declared early: the tenant banks read them)
  logic [SLICES-1:0]                 sl_y_en, sl_y_tenant, sl_acc_ready, sl_ovf;
  logic [SLICES-1:0][1:0]            sl_y_bank;
  logic [SLICES-1:0][SID_W-1:0]      sl_y_sid;
  logic [SLICES-1:0][ADDR_W-1:0]     sl_y_addr;
  logic [SLICES-1:0][SC*DATA_W-1:0]  sl_y_data;
  logic [SLICES-1:0]                 sl_tag_valid;

  assign held[0] = count_a;
  assign held[1] = count_b;

  part_ctrl #(.WORK_W(WORK_W)) u_part (
    .clk, .rst_n, .mode, .active, .work, .cap,
    .req, .rel, .grant_valid, .grant_keep, .grant_count,
    .count_a, .count_b, .feed_req, .feeding, .feed_ok
  );

  // ---------------------------------------------------------------- slice ownership
  logic [SLICES-1:0] own_a, own_b, feed_b;
  logic [SLICES-1:0][1:0] pos;          // position of the slice in its owner's partition
  logic [2:0] start_b;
  assign start_b = 3'd4 - count_b;

  for (genvar s = 0; s < SLICES; s++) begin : g_own
    assign own_a[s]  = 3'(s) < count_a;
    assign own_b[s]  = 3'(s) >= start_b;
    assign feed_b[s] = own_b[s] && 3'(s) == start_b;
    assign pos[s]    = own_b[s] ? 2'(3'(s) - start_b) : 2'(s);
  end

  // ---------------------------------------------------------------- per tenant
  logic signed [DATA_W-1:0] skewed [2][ROWS];

  for (genvar t = 0; t < 2; t++) begin : g_tenant
    logic host_ok;
    assign host_ok = !busy[t];

    tenant_ctrl #(
      .TENANT(t), .ROWS(ROWS), .SC(SC), .SLICES(SLICES), .ADDR_W(ADDR_W), .BIAS_AW(BIAS_AW),
      .ACC_DEPTH(ACC_DEPTH), .DIM_W(DIM_W), .WORK_W(WORK_W)
    ) u_ctrl (
      .clk, .rst_n,
      .q_push(q_push[t]), .q_ready(q_ready[t]), .q_m(q_m[t]), .q_kt(q_kt[t]), .q_nt(q_nt[t]),
      .q_n(q_n[t]), .q_x_base(q_x_base[t]), .q_w_base(q_w_base[t]), .q_b_base(q_b_base[t]),
      .q_y_base(q_y_base[t]), .q_scale(q_scale[t]), .q_shift(q_shift[t]), .q_relu(q_relu[t]),
      .q_work(q_work[t]),
      .max_slices(max_slices[t]), .overlap_en, .hold(hold[t]),
      .busy(busy[t]), .layers_done(layers_done[t]), .work(work[t]),
      .cap(cap[t]), .req(req[t]), .rel(rel[t]), .grant_valid(grant_valid[t]),
      .grant_keep(grant_keep[t]), .grant_count(grant_count[t]), .held(held[t]),
      .feed_req(feed_req[t]), .feeding(feeding[t]), .feed_ok(feed_ok[t]),
      .adv(adv[t]), .slices_ready(slices_ready[t]), .w_load(w_load_t[t]), .w_swap(w_swap_t[t]),
      .w_rot(w_rot[t]),
      .x_rd_en(x_rd_en[t]), .x_rd_addr(x_rd_addr[t]), .feed_valid(feed_valid[t]),
      .w_rd_en(w_rd_en[t]), .w_rd_addr(w_rd_addr[t]), .b_rd_en(b_rd_en[t]), .b_rd_addr(b_rd_addr[t]),
      .tap_valid(tap_valid[t]), .tap_first(tap_first[t]), .tap_last(tap_last[t]),
      .tap_row(tap_row[t]), .tap_sid(tap_sid[t]),
      .cfg_we(cfg_we[t]), .cfg_pos_we(cfg_pos_we[t]), .cfg_sid(cfg_sid[t]), .cfg_rot(cfg_rot[t]),
      .cfg_nvalid(cfg_nvalid[t]), .cfg_y_base(cfg_y_base[t]), .cfg_y_stride(cfg_y_stride[t]),
      .cfg_scale(cfg_scale[t]), .cfg_shift(cfg_shift[t]), .cfg_relu(cfg_relu[t]),
      .y_ev(y_ev[t]), .y_ev_sid(y_ev_sid[t])
    );

    // X buffer and skew
    logic unused_x_valid, unused_skew_ready, unused_skew_valid;
    logic signed [DATA_W-1:0] x_lane [ROWS];

    bram_sdp #(.DATA_W(ROWS*DATA_W), .DEPTH(MEM_DEPTH), .ADDR_W(ADDR_W)) u_x (
      .clk, .rst_n, .wr_en(host_ok && x_wr_en[t]), .wr_addr(x_wr_addr[t]), .wr_data(x_wr_data[t]),
      .rd_en(x_rd_en[t]), .rd_addr(x_rd_addr[t]), .rd_data(x_word[t]), .rd_valid(unused_x_valid)
    );
    for (genvar r = 0; r < ROWS; r++) begin : g_x
      assign x_lane[r] = x_word[t][r*DATA_W +: DATA_W];
    end
    skew_buf #(.ROWS(ROWS), .DATA_W(DATA_W)) u_skew (
      .clk, .rst_n, .advance(adv[t]), .in_valid(feed_valid[t]), .in_ready(unused_skew_ready),
      .in_data(x_lane), .out_valid(unused_skew_valid), .out_data(skewed[t])
    );

    // W, bias and Y: 4 banks of 3 lanes
    logic [SLICES-1:0][SC*DATA_W-1:0] y_bank_rd;
    logic [SLICES-1:0] y_bank_rd_valid;

    for (genvar b = 0; b < SLICES; b++) begin : g_bank
      logic unused_w_valid, unused_b_valid;
      logic y_we;
      logic [ADDR_W-1:0] y_waddr;
      logic [SC*DATA_W-1:0] y_wdata;

      bram_sdp #(.DATA_W(SC*DATA_W), .DEPTH(MEM_DEPTH), .ADDR_W(ADDR_W)) u_w (
        .clk, .rst_n, .wr_en(host_ok && w_wr_en[t]), .wr_addr(w_wr_addr[t]),
        .wr_data(w_wr_data[t][b*SC*DATA_W +: SC*DATA_W]),
        .rd_en(w_rd_en[t][b]), .rd_addr(w_rd_addr[t][b]), .rd_data(w_bank_data[t][b]),
        .rd_valid(unused_w_valid)
      );
      bram_sdp #(.DATA_W(SC*BIAS_W), .DEPTH(BIAS_DEPTH), .ADDR_W(BIAS_AW)) u_b (
        .clk, .rst_n, .wr_en(host_ok && bias_wr_en[t]), .wr_addr(bias_wr_addr[t][BIAS_AW-1:0]),
        .wr_data(bias_wr_data[t][b*SC*BIAS_W +: SC*BIAS_W]),
        .rd_en(b_rd_en[t][b]), .rd_addr(b_rd_addr[t][b]), .rd_data(b_bank_data[t][b]),
        .rd_valid(unused_b_valid)
      );

      // Y bank b of tenant t takes the row from the slice that holds group g with g mod 4 == b
      always_comb begin
        y_we = 1'b0;
        y_waddr = y_wr_addr[t];
        y_wdata = y_wr_data[t][b*SC*DATA_W +: SC*DATA_W];
        for (int s = 0; s < SLICES; s++)
          if (sl_y_en[s] && sl_y_tenant[s] == 1'(t) && sl_y_bank[s] == 2'(b)) begin
            y_we = 1'b1;
            y_waddr = sl_y_addr[s];
            y_wdata = sl_y_data[s];
          end
        if (!y_we && host_ok && y_wr_en[t]) y_we = 1'b1;
      end

      bram_sdp #(.DATA_W(SC*DATA_W), .DEPTH(MEM_DEPTH), .ADDR_W(ADDR_W)) u_y (
        .clk, .rst_n, .wr_en(y_we), .wr_addr(y_waddr), .wr_data(y_wdata),
        .rd_en(host_ok && y_rd_en[t]), .rd_addr(y_rd_addr[t]), .rd_data(y_bank_rd[b]),
        .rd_valid(y_bank_rd_valid[b])
      );
      assign y_rd_data[t][b*SC*DATA_W +: SC*DATA_W] = y_bank_rd[b];
    end
    assign y_rd_valid[t] = y_bank_rd_valid[0];

    // Y rows written for this tenant (tile bookkeeping in tenant_ctrl)
    for (genvar s = 0; s < SLICES; s++) begin : g_ev
      assign y_ev[t][s]     = sl_y_en[s] && sl_y_tenant[s] == 1'(t);
      assign y_ev_sid[t][s] = sl_y_sid[s];
    end
  end

  // ---------------------------------------------------------------- array
  logic [SLICES-1:0] en, w_load, w_swap;
  logic signed [DATA_W-1:0] w_in [COLS], unused_w_out [COLS], unused_a_out [ROWS];
  logic [COLS-1:0] mul_en, unused_mul_en_out;
  dnn_pkg::psum_t psum [COLS];

  for (genvar s = 0; s < SLICES; s++) begin : g_slice_ctl
    logic [1:0] wbank;
    assign en[s]     = own_a[s] ? adv[0]      : own_b[s] ? adv[1]      : 1'b0;
    assign w_load[s] = own_a[s] ? w_load_t[0] : own_b[s] ? w_load_t[1] : 1'b0;
    assign w_swap[s] = own_a[s] ? w_swap_t[0] : own_b[s] ? w_swap_t[1] : 1'b0;
    assign wbank     = (own_b[s] ? w_rot[1] : w_rot[0]) + pos[s];
    for (genvar c = 0; c < SC; c++) begin : g_col
      assign w_in[s*SC + c]   = own_b[s] ? w_bank_data[1][wbank][c*DATA_W +: DATA_W]
                                         : w_bank_data[0][wbank][c*DATA_W +: DATA_W];
      assign mul_en[s*SC + c] = own_a[s] || own_b[s];
    end
  end

  systolic_array #(.ROWS(ROWS), .COLS(COLS), .DATA_W(DATA_W), .SLICE_COLS(SC)) u_array (
    .clk, .rst_n, .en, .w_load, .w_swap, .feed_b,
    .w_in, .w_out(unused_w_out), .a_in(skewed[0]), .b_in(skewed[1]), .a_out(unused_a_out),
    .mul_en_in(mul_en), .mul_en_out(unused_mul_en_out), .psum_out(psum)
  );

  // ---------------------------------------------------------------- slice back ends

  for (genvar s = 0; s < SLICES; s++) begin : g_out
    logic t;                               // owner (valid when owned)
    logic [1:0] p, cbank;
    dnn_pkg::psum_t col_psum [SC];
    assign t = own_b[s];
    assign p = pos[s];
    assign cbank = cfg_rot[t] + p;
    assign sl_tag_valid[s] = (own_a[s] || own_b[s]) && tap_valid[t][p];
    for (genvar c = 0; c < SC; c++) begin : g_psum
      assign col_psum[c] = psum[s*SC + c];
    end

    out_slice #(.SC(SC), .ACC_DEPTH(ACC_DEPTH), .ADDR_W(ADDR_W), .NSID(4)) u_slice (
      .clk, .rst_n, .en(en[s]), .psum_in(col_psum),
      .tag_valid(sl_tag_valid[s]), .tag_first(tap_first[t][p]), .tag_last(tap_last[t][p]),
      .tag_row(tap_row[t][p]), .tag_sid(tap_sid[t][p]), .acc_ready(sl_acc_ready[s]),
      .cfg_we((own_a[s] || own_b[s]) && cfg_pos_we[t][p]), .cfg_sid(cfg_sid[t]), .cfg_tenant(t),
      .cfg_bank(cbank), .cfg_nvalid(cfg_nvalid[t][p]), .cfg_y_base(cfg_y_base[t][p]),
      .cfg_y_stride(cfg_y_stride[t]), .cfg_scale(cfg_scale[t]), .cfg_shift(cfg_shift[t]),
      .cfg_relu(cfg_relu[t]), .cfg_bias(b_bank_data[t][cbank]),
      .y_wr_en(sl_y_en[s]), .y_wr_tenant(sl_y_tenant[s]), .y_wr_bank(sl_y_bank[s]),
      .y_wr_sid(sl_y_sid[s]), .y_wr_addr(sl_y_addr[s]), .y_wr_data(sl_y_data[s]),
      .ovf_clr, .ovf(sl_ovf[s])
    );
  end

  // A tenant advances only when every slice it owns can take the row arriving there.
  always_comb begin
    slices_ready = 2'b11;
    for (int s = 0; s < SLICES; s++) begin
      if (own_a[s] && sl_tag_valid[s] && !sl_acc_ready[s]) slices_ready[0] = 1'b0;
      if (own_b[s] && sl_tag_valid[s] && !sl_acc_ready[s]) slices_ready[1] = 1'b0;
    end
  end

  assign ovf = |sl_ovf;

endmodule : mt_core
