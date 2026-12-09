// tenant_ctrl.sv - runs one tenant's layers on the slices part_ctrl gives it (M4, docs/m4-design.md).
//
// One tenant_ctrl per tenant. It replaces tile_ctrl + the datapath state machine of M2 for the
// slice-based core (mt_core). Three small machines work one after another on a stream of passes:
//
//   layer queue --> sequencer --pass--> loader --loaded--> feeder --> rows into the array
//                   (tiles, kt)          (W rows into       (swap, then M rows of X,
//                       ^                 the shadow regs)   tag per row)
//                       | req/grant/rel
//                    part_ctrl
//
// Sequencer: for each layer, walks N tiles of G slices (G from part_ctrl, 3 outputs per slice) and,
// inside each N tile, the K tiles (D3: N outer, K inner). At each N tile it asks part_ctrl for
// slices, reads the tile's bias from the 4 bias banks and writes one settings entry (sid) into each
// out_slice of the partition. Then it hands out one pass per K tile.
//
// Output group g = n / 3 lives in bank g mod 4 of word q = g / 4 (docs/m4-design.md 3.4). A tile
// covers groups g0 .. g0+G-1; position p of the partition gets group g0+p, so bank (g0+p) mod 4,
// and the banks below g0 mod 4 use word q+1. mt_core does the bank rotation; this module gives it
// rot = g0 mod 4 and the two word addresses.
//
// Loader: reads ROWS W rows (bottom row first) from the 4 W banks into the shadow registers.
// Feeder: pulses w_swap, then streams M rows of X with one tag per row.
//
// Weight-load overlap (overlap_en = 1): the loader fills the shadow registers for pass k+1 as soon as
// pass k has swapped, and the feeder swaps for pass k+1 at the first safe edge. Counting the edge
// that accepts row 0 of pass k as edge 0, PE(r, c) last uses its weight at edge M+ROWS+w-2
// (w = 3G columns), so the swap may happen on that edge or later (cnt == E with advance, or
// cnt > E). With overlap_en = 0 the loader waits until the previous pass has drained and, for a
// last-K pass, until its Y rows are written: the M2 order.
//
// Slices change hands only when a tenant has nothing in flight: if part_ctrl says the count
// changes, the tenant waits until every Y row is written, then releases (rel) and asks again.
// A tile is finished when M x G Y rows carrying its sid have been written (y_ev_*).
//
// Rules: synthesizable only, no initial blocks or delays, synchronous active-low reset.

module tenant_ctrl
#(
  parameter int TENANT    = 0,           // 0 = A (grows from the left), 1 = B (from the right)
  parameter int ROWS      = dnn_pkg::ROWS,
  parameter int SC        = 3,           // columns per slice
  parameter int SLICES    = 4,
  parameter int ADDR_W    = 12,
  parameter int BIAS_AW   = 9,
  parameter int ACC_DEPTH = 1024,
  parameter int DIM_W     = 16,
  parameter int WORK_W    = 32,
  parameter int QDEPTH    = 8,
  parameter int NSID      = 4,
  localparam int M_W      = $clog2(ACC_DEPTH+1),
  localparam int ROW_AW   = $clog2(ACC_DEPTH > 1 ? ACC_DEPTH : 2),
  localparam int SID_W    = $clog2(NSID > 1 ? NSID : 2),
  localparam int NV_W     = $clog2(SC + 1),
  localparam int TAGS     = ROWS + SC*SLICES + 1
) (
  input  logic clk,
  input  logic rst_n,

  // layer queue (firmware pushes all layers of a network, then waits for layers_done)
  input  logic                        q_push,
  output logic                        q_ready,
  input  logic [M_W-1:0]              q_m,
  input  logic [DIM_W-1:0]            q_kt,        // ceil(K / ROWS)
  input  logic [DIM_W-1:0]            q_nt,        // ceil(N / 12): Y words per row
  input  logic [DIM_W-1:0]            q_n,         // real N
  input  logic [ADDR_W-1:0]           q_x_base,
  input  logic [ADDR_W-1:0]           q_w_base,
  input  logic [ADDR_W-1:0]           q_b_base,
  input  logic [ADDR_W-1:0]           q_y_base,
  input  logic [dnn_pkg::SCALE_W-1:0] q_scale,
  input  logic [dnn_pkg::SHIFT_W-1:0] q_shift,
  input  logic                        q_relu,
  input  logic [WORK_W-1:0]           q_work,      // work left in the network from this layer on

  input  logic [2:0]                  max_slices,  // 0 = no limit (test and experiment knob)
  input  logic                        overlap_en,
  input  logic                        hold,        // test: freeze this tenant's advance
  output logic                        busy,
  output logic [15:0]                 layers_done,
  output logic [WORK_W-1:0]           work,

  // part_ctrl
  output logic [2:0]                  cap,
  output logic                        req,
  output logic                        rel,
  input  logic                        grant_valid,
  input  logic                        grant_keep,
  input  logic [2:0]                  grant_count,
  input  logic [2:0]                  held,        // slices this tenant owns now
  output logic                        feed_req,
  output logic                        feeding,
  input  logic                        feed_ok,

  // array control for this tenant's slices
  output logic                        adv,
  input  logic                        slices_ready,
  output logic                        w_load,
  output logic                        w_swap,
  output logic [1:0]                  w_rot,       // bank of partition position 0 for w_load data

  // buffer reads
  output logic                        x_rd_en,
  output logic [ADDR_W-1:0]           x_rd_addr,
  output logic                        feed_valid,  // the X word on the BRAM output is a row
  output logic [SLICES-1:0]           w_rd_en,
  output logic [SLICES-1:0][ADDR_W-1:0]  w_rd_addr,
  output logic [SLICES-1:0]           b_rd_en,
  output logic [SLICES-1:0][BIAS_AW-1:0] b_rd_addr,

  // tag seen by partition position p (the advance its deskewed sums arrive)
  output logic [SLICES-1:0]             tap_valid,
  output logic [SLICES-1:0]             tap_first,
  output logic [SLICES-1:0]             tap_last,
  output logic [SLICES-1:0][ROW_AW-1:0] tap_row,
  output logic [SLICES-1:0][SID_W-1:0]  tap_sid,

  // settings for partition positions 0..G-1 (bias comes from the bias banks, rotated by mt_core)
  output logic                          cfg_we,
  output logic [SLICES-1:0]             cfg_pos_we,
  output logic [SID_W-1:0]              cfg_sid,
  output logic [1:0]                    cfg_rot,
  output logic [SLICES-1:0][NV_W-1:0]   cfg_nvalid,
  output logic [SLICES-1:0][ADDR_W-1:0] cfg_y_base,
  output logic [ADDR_W-1:0]             cfg_y_stride,
  output logic [dnn_pkg::SCALE_W-1:0]   cfg_scale,
  output logic [dnn_pkg::SHIFT_W-1:0]   cfg_shift,
  output logic                          cfg_relu,

  // Y rows written for this tenant, per slice, with their sid
  input  logic [SLICES-1:0]             y_ev,
  input  logic [SLICES-1:0][SID_W-1:0]  y_ev_sid
);

  if (SLICES != 4 || SC != 3) begin : g_geometry
    $error("tenant_ctrl: M4 assumes 4 slices of 3 columns (bank rotation, part_ctrl rules)");
  end

  localparam int CNT_W = 16;
  localparam int TGT_W = M_W + 3;

  // ---------------------------------------------------------------- layer queue
  typedef struct packed {
    logic [M_W-1:0]              m;
    logic [DIM_W-1:0]            kt, nt, n;
    logic [ADDR_W-1:0]           x_base, w_base, b_base, y_base;
    logic [dnn_pkg::SCALE_W-1:0] scale;
    logic [dnn_pkg::SHIFT_W-1:0] shift;
    logic                        relu;
    logic [WORK_W-1:0]           work;
  } layer_t;

  layer_t queue [QDEPTH];
  logic [$clog2(QDEPTH)-1:0] q_wp, q_rp;
  logic [$clog2(QDEPTH+1)-1:0] q_count;
  logic q_pop;

  assign q_ready = (q_count != QDEPTH[$clog2(QDEPTH+1)-1:0]);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      q_wp <= '0;
      q_rp <= '0;
      q_count <= '0;
    end else begin
      if (q_push && q_ready) begin
        queue[q_wp] <= '{q_m, q_kt, q_nt, q_n, q_x_base, q_w_base, q_b_base, q_y_base,
                         q_scale, q_shift, q_relu, q_work};
        q_wp <= q_wp + 1'b1;
      end
      if (q_pop) q_rp <= q_rp + 1'b1;
      q_count <= q_count + (q_push && q_ready) - q_pop;
    end
  end

  // ---------------------------------------------------------------- tile bookkeeping (per sid)
  logic [NSID-1:0]            sid_busy, sid_last_layer;
  logic [TGT_W-1:0]           sid_target [NSID];
  logic [TGT_W-1:0]           sid_count  [NSID];
  logic [NSID-1:0]            sid_retire;
  logic                       sid_alloc;
  logic [SID_W-1:0]           sid_next;
  logic [TGT_W-1:0]           alloc_target;
  logic                       alloc_last_layer;

  for (genvar j = 0; j < NSID; j++) begin : g_sid
    logic [2:0] hits;
    always_comb begin
      hits = '0;
      for (int s = 0; s < SLICES; s++) hits += 3'(y_ev[s] && y_ev_sid[s] == SID_W'(j));
    end
    assign sid_retire[j] = sid_busy[j] && sid_count[j] == sid_target[j];
    always_ff @(posedge clk) begin
      if (!rst_n) begin
        sid_busy[j] <= 1'b0;
        sid_last_layer[j] <= 1'b0;
        sid_count[j] <= '0;
        sid_target[j] <= '0;
      end else if (sid_alloc && sid_next == SID_W'(j)) begin
        sid_busy[j] <= 1'b1;
        sid_last_layer[j] <= alloc_last_layer;
        sid_count[j] <= '0;
        sid_target[j] <= alloc_target;
      end else begin
        sid_count[j] <= sid_count[j] + TGT_W'(hits);
        if (sid_retire[j]) sid_busy[j] <= 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------- sequencer
  typedef enum logic [2:0] {S_IDLE, S_TILE, S_RELWAIT, S_BIAS, S_SET, S_PASS} seq_t;
  seq_t seq;
  layer_t L;
  logic [DIM_W-1:0]  kt, n_left;
  logic [1:0]        rot;                 // g0 mod 4
  logic [ADDR_W-1:0] ktrows;              // KT * ROWS: W words per N word
  logic [ADDR_W-1:0] w_q, b_q, y_q;       // W, bias, Y addresses of N word q = g0 / 4
  logic [ADDR_W-1:0] x_kt, w_kt;          // running addresses of the current K tile
  logic [2:0]        g;                   // slices in this tile
  logic              empty_layer, pipe_idle;
  logic [2:0]        n_groups_cap, lim;

  // pass handed from the sequencer to the loader
  typedef struct packed {
    logic [ADDR_W-1:0] x, w0, w1;
    logic [M_W-1:0]    m;
    logic [2:0]        g;
    logic [1:0]        rot;
    logic              first, last;
    logic [SID_W-1:0]  sid;
  } pass_t;

  pass_t pass_out;
  logic  pass_valid, pass_take;

  assign empty_layer = (queue[q_rp].m == '0 || queue[q_rp].kt == '0 || queue[q_rp].n == '0);
  assign q_pop = (seq == S_IDLE) && (q_count != '0);

  // ceil(n_left / 3), at most 4, and the max_slices knob
  assign n_groups_cap = (n_left > DIM_W'(9)) ? 3'd4 : (n_left > DIM_W'(6)) ? 3'd3 :
                        (n_left > DIM_W'(3)) ? 3'd2 : 3'd1;
  assign lim = (max_slices == '0 || max_slices > 3'd4) ? 3'd4 : max_slices;
  assign cap = (n_groups_cap < lim) ? n_groups_cap : lim;

  assign req      = (seq == S_TILE) && !sid_busy[sid_next];
  assign sid_alloc = (seq == S_SET);
  assign alloc_target = (g == 3'd1) ? TGT_W'(L.m) :
                        (g == 3'd2) ? TGT_W'(L.m) << 1 :
                        (g == 3'd3) ? TGT_W'(L.m) + (TGT_W'(L.m) << 1) : TGT_W'(L.m) << 2;
  assign alloc_last_layer = (n_left <= DIM_W'(3) * DIM_W'(g));

  assign pass_valid = (seq == S_PASS);
  assign pass_out = '{x: x_kt, w0: w_kt, w1: w_kt + ktrows, m: L.m, g: g, rot: rot,
                      first: (kt == '0), last: (kt == L.kt - 1'b1), sid: sid_next};

  // bias reads for the tile (S_BIAS), data arrives in S_SET
  // bank b holds the next N word when b < g0 mod 4
  logic [SLICES-1:0] next_word, ld_next_word;
  assign next_word    = SLICES'((5'd1 << rot) - 5'd1);

  for (genvar b = 0; b < SLICES; b++) begin : g_bias_rd
    assign b_rd_en[b]   = (seq == S_BIAS);
    assign b_rd_addr[b] = BIAS_AW'(b_q + ADDR_W'(next_word[b]));
  end

  // settings for each partition position
  assign cfg_we       = (seq == S_SET);
  assign cfg_sid      = sid_next;
  assign cfg_rot      = rot;
  assign cfg_y_stride = ADDR_W'(L.nt);
  assign cfg_scale    = L.scale;
  assign cfg_shift    = L.shift;
  assign cfg_relu     = L.relu;
  for (genvar p = 0; p < SLICES; p++) begin : g_cfg
    assign cfg_pos_we[p] = cfg_we && (3'(p) < g);
    assign cfg_nvalid[p] = (n_left >= DIM_W'(3*p + 3)) ? NV_W'(3) :
                           (n_left > DIM_W'(3*p)) ? NV_W'(n_left - DIM_W'(3*p)) : NV_W'(0);
    assign cfg_y_base[p] = y_q + ADDR_W'(3'(rot) + 3'(p) >= 3'd4);
  end

  assign work = (seq != S_IDLE) ? L.work : '0;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      seq <= S_IDLE;
      L <= '0;
      kt <= '0;
      n_left <= '0;
      rot <= '0;
      ktrows <= '0;
      {w_q, b_q, y_q, x_kt, w_kt} <= '0;
      g <= '0;
      sid_next <= '0;
      rel <= 1'b0;
    end else begin
      rel <= 1'b0;
      case (seq)
        S_IDLE: begin
          if (q_count != '0) begin
            L <= queue[q_rp];
            if (!empty_layer) begin
              n_left <= queue[q_rp].n;
              rot    <= '0;
              ktrows <= ADDR_W'(queue[q_rp].kt * ROWS);
              w_q    <= queue[q_rp].w_base;
              b_q    <= queue[q_rp].b_base;
              y_q    <= queue[q_rp].y_base;
              seq    <= S_TILE;
            end
          end else if (held != '0 && pipe_idle && !rel) begin
            rel <= 1'b1;                                  // nothing left: give the slices back
          end
        end

        S_TILE: if (grant_valid) begin
          if (grant_keep) begin
            seq <= S_BIAS;                                // same slices: g is unchanged
          end else if (grant_count != '0) begin
            g   <= grant_count;
            seq <= S_BIAS;
          end else begin
            seq <= S_RELWAIT;
          end
        end

        S_RELWAIT: if (pipe_idle && !rel) begin
          rel <= 1'b1;
          seq <= S_TILE;
        end

        S_BIAS: seq <= S_SET;

        S_SET: begin
          kt   <= '0;
          x_kt <= L.x_base;
          w_kt <= w_q;
          seq  <= S_PASS;
        end

        S_PASS: if (pass_take) begin
          if (kt != L.kt - 1'b1) begin                   // next K tile of this N tile
            kt   <= kt + 1'b1;
            x_kt <= x_kt + ADDR_W'(L.m);
            w_kt <= w_kt + ADDR_W'(ROWS);
          end else begin                                  // N tile issued
            sid_next <= sid_next + 1'b1;
            rot      <= rot + 2'(g);
            if (3'(rot) + g >= 3'd4) begin                // next tile starts in the next N word
              w_q <= w_q + ktrows;
              b_q <= b_q + 1'b1;
              y_q <= y_q + 1'b1;
            end
            if (n_left > DIM_W'(3) * DIM_W'(g)) begin
              n_left <= n_left - DIM_W'(3) * DIM_W'(g);
              seq    <= S_TILE;
            end else begin
              n_left <= '0;
              seq    <= S_IDLE;
            end
          end
        end

        default: seq <= S_IDLE;
      endcase
    end
  end

  // ---------------------------------------------------------------- loader
  typedef enum logic [1:0] {LD_IDLE, LD_LOAD, LD_DONE} ld_t;
  ld_t ld;
  pass_t lp;                              // pass being loaded / loaded
  assign ld_next_word = SLICES'((5'd1 << lp.rot) - 5'd1);
  localparam int WI_W = $clog2(ROWS+1);
  logic [WI_W-1:0] w_issued;
  logic shadow_free, prev_drained, w_rd_valid;

  // feeder state used by the loader
  typedef enum logic [1:0] {FD_IDLE, FD_WAIT, FD_FEED} fd_t;
  fd_t fd;
  pass_t fp;                              // pass being fed, or the last one fed
  logic fp_valid;
  logic [CNT_W-1:0] cnt;                  // advances since the swap of fp
  logic [M_W-1:0] rows_fed;
  logic [CNT_W-1:0] fp_last_use, fp_drain;

  assign fp_last_use = CNT_W'(fp.m) + CNT_W'(ROWS - 2) + CNT_W'(SC) * CNT_W'(fp.g);
  assign fp_drain    = CNT_W'(fp.m) + CNT_W'(ROWS) + CNT_W'(SC) * CNT_W'(fp.g);
  assign prev_drained = !fp_valid ||
                        (fd == FD_IDLE && cnt >= fp_drain && !(fp.last && sid_busy[fp.sid]));

  assign pass_take = pass_valid && ld == LD_IDLE && shadow_free && (overlap_en || prev_drained);
  assign w_rot = lp.rot;

  for (genvar b = 0; b < SLICES; b++) begin : g_w_rd
    assign w_rd_en[b]   = (ld == LD_LOAD) && w_issued < WI_W'(ROWS);
    assign w_rd_addr[b] = (ld_next_word[b] ? lp.w1 : lp.w0) + ADDR_W'(ROWS - 1) - ADDR_W'(w_issued);
  end
  assign w_load = w_rd_valid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ld <= LD_IDLE;
      lp <= '0;
      w_issued <= '0;
      w_rd_valid <= 1'b0;
    end else begin
      w_rd_valid <= w_rd_en[0];
      case (ld)
        LD_IDLE: if (pass_take) begin
          lp <= pass_out;
          w_issued <= '0;
          ld <= LD_LOAD;
        end
        LD_LOAD: begin
          if (w_rd_en[0]) w_issued <= w_issued + 1'b1;
          else if (!w_rd_valid) ld <= LD_DONE;           // last row is in the shadow registers
        end
        LD_DONE: if (fd == FD_IDLE) ld <= LD_IDLE;       // feeder takes the pass
        default: ld <= LD_IDLE;
      endcase
    end
  end

  // ---------------------------------------------------------------- feeder
  logic swap_ok;
  pass_t np;                              // next pass to feed (taken from the loader)

  assign swap_ok  = !fp_valid || cnt > fp_last_use || (cnt == fp_last_use && adv);
  assign feed_req = (fd == FD_WAIT) && swap_ok;
  assign w_swap   = (fd == FD_WAIT) && swap_ok && feed_ok;
  assign feeding  = (fd == FD_FEED);
  assign feed_valid = (fd == FD_FEED);
  assign x_rd_en  = (fd == FD_IDLE && ld == LD_DONE) ||
                    (fd == FD_FEED && adv && rows_fed < fp.m - 1'b1);
  assign x_rd_addr = (fd == FD_IDLE) ? lp.x : fp.x + ADDR_W'(rows_fed) + 1'b1;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fd <= FD_IDLE;
      np <= '0;
      fp <= '0;
      fp_valid <= 1'b0;
      cnt <= '0;
      rows_fed <= '0;
      shadow_free <= 1'b1;
    end else begin
      if (adv && cnt != '1) cnt <= cnt + 1'b1;
      if (pass_take) shadow_free <= 1'b0;
      case (fd)
        FD_IDLE: if (ld == LD_DONE) begin                // prime: row 0 is read now
          np <= lp;
          fd <= FD_WAIT;
        end
        FD_WAIT: if (w_swap) begin
          fp <= np;
          fp_valid <= 1'b1;
          cnt <= '0;
          rows_fed <= '0;
          shadow_free <= 1'b1;
          fd <= FD_FEED;
        end
        FD_FEED: if (adv) begin
          rows_fed <= rows_fed + 1'b1;
          if (rows_fed == fp.m - 1'b1) fd <= FD_IDLE;
        end
        default: fd <= FD_IDLE;
      endcase
      if (rel) fp_valid <= 1'b0;                          // slices change: old timing no longer applies
    end
  end

  assign pipe_idle = (sid_busy == '0) && ld == LD_IDLE && fd == FD_IDLE && !pass_valid;

  // ---------------------------------------------------------------- advance and tags
  typedef struct packed {
    logic              valid, first, last;
    logic [ROW_AW-1:0] row;
    logic [SID_W-1:0]  sid;
  } tag_t;
  tag_t tags [TAGS];

  assign adv = (held != '0) && !hold && slices_ready;

  always_ff @(posedge clk) begin
    if (!rst_n || rel) begin
      tags <= '{default: '0};                             // released slices must not see old rows
    end else if (adv) begin
      tags[0] <= '{feed_valid, fp.first, fp.last, ROW_AW'(rows_fed), fp.sid};
      for (int i = 1; i < TAGS; i++) tags[i] <= tags[i-1];
    end
  end

  for (genvar p = 0; p < SLICES; p++) begin : g_tap
    localparam int IDX = ROWS + SC*(p+1);
    assign tap_valid[p] = tags[IDX].valid;
    assign tap_first[p] = tags[IDX].first;
    assign tap_last[p]  = tags[IDX].last;
    assign tap_row[p]   = tags[IDX].row;
    assign tap_sid[p]   = tags[IDX].sid;
  end

  // ---------------------------------------------------------------- status
  logic [2:0] retired_layers;
  always_comb begin
    retired_layers = '0;
    for (int j = 0; j < NSID; j++) retired_layers += 3'(sid_retire[j] && sid_last_layer[j]);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) layers_done <= '0;
    else layers_done <= layers_done + 16'(retired_layers) +
                        16'(seq == S_IDLE && q_count != '0 && empty_layer);
  end

  assign busy = (q_count != '0) || seq != S_IDLE || !pipe_idle;

endmodule : tenant_ctrl
