// tile_ctrl.sv - layer sequencer for the single-tenant datapath.
//
// Job: run one layer Y = X * W + bias by sending the datapath one command per
// (nt, kt) tile pass. The datapath does the work inside a pass (load weights
// bottom row first, swap, stream all M rows of X, drain, accumulate, write Y);
// tile_ctrl only walks the loops and works out the addresses.
// Command contract and buffer layout: docs/datapath.md.
//
//               +------------------ tile_ctrl ------------------+
//  start, cfg ->| IDLE -> ISSUE -> WAIT --+                     |-> cmd_valid + cmd_* fields
//               |          ^              | next (nt, kt)       |<- cmd_ready  (datapath idle)
//               |          +--------------+                     |<- dp_done    (pass finished)
//               |                  last tile -> IDLE, done = 1  |-> busy, done
//               +-----------------------------------------------+
//
// Loop order (D3): N tiles outside, K tiles inside, all M rows in every pass.
//
//   for nt in 0 .. NT-1
//     for kt in 0 .. KT-1
//       send command:
//         x_base    = cfg_x_base + kt*M               (X stored K slice by K slice)
//         w_base    = cfg_w_base + (nt*KT + kt)*ROWS  (weight row 0 of tile (nt, kt))
//         bias_addr = cfg_b_base + nt
//         y_base    = cfg_y_base + nt,  y_stride = NT (Y stored row-major, NT words per row)
//         m = M,  n = min(COLS, N - nt*COLS)          (columns used in this N tile)
//         first_k = (kt == 0)        accumulator starts from 0
//         last_k  = (kt == KT-1)     sum is complete: requantize and write Y
//       wait for dp_done
//   done
//
// The addresses are running sums, so there is no multiply in hardware:
//   x_tile steps by M per K tile and goes back to cfg_x_base when kt wraps,
//   w_tile steps by ROWS every pass (W tiles are stored in (nt, kt) order),
//   b_addr and y_col step by 1 when kt wraps,
//   n_left counts down the columns not yet covered, COLS per N tile.
//
// Firmware sets the counts: cfg_kt = ceil(K/ROWS), cfg_nt = ceil(N/COLS), and
// cfg_n is the real N (so the last N tile can be narrower than COLS). The loader
// zero-pads K. A layer with M, KT or NT equal to 0 finishes at once with no commands.
//
// The previous version of this module ran the weight load, swap and X feed itself
// and overlapped the next tile's weight load with the drain. It is kept on the
// branch hhlong7/tile-ctrl-overlap for the M4 shadow-weight improvement.

module tile_ctrl
#(
  parameter int ROWS      = dnn_pkg::ROWS,
  parameter int COLS      = dnn_pkg::COLS,
  parameter int DIM_W     = 16,     // KT, NT, N
  parameter int ADDR_W    = 12,     // X / W / bias / Y buffer address width (datapath ADDR_W)
  parameter int ACC_DEPTH = 1024,   // accumulator rows (datapath ACC_DEPTH)
  localparam int M_W      = $clog2(ACC_DEPTH+1),
  localparam int N_W      = $clog2(COLS+1)
) (
  input  logic clk,
  input  logic rst_n,

  // layer config, sampled when start is high in IDLE
  input  logic                        start,
  input  logic [M_W-1:0]              cfg_m,       // M rows, 1..ACC_DEPTH
  input  logic [DIM_W-1:0]            cfg_kt,      // ceil(K / ROWS)
  input  logic [DIM_W-1:0]            cfg_nt,      // ceil(N / COLS)
  input  logic [DIM_W-1:0]            cfg_n,       // real N, in ((NT-1)*COLS, NT*COLS]
  input  logic [ADDR_W-1:0]           cfg_x_base,
  input  logic [ADDR_W-1:0]           cfg_w_base,
  input  logic [ADDR_W-1:0]           cfg_b_base,
  input  logic [ADDR_W-1:0]           cfg_y_base,
  input  logic [dnn_pkg::SCALE_W-1:0] cfg_scale,
  input  logic [dnn_pkg::SHIFT_W-1:0] cfg_shift,
  input  logic                        cfg_relu,
  output logic                        busy,
  output logic                        done,        // high from the end of a layer until the next start

  // command port to the datapath: one command per (nt, kt) pass
  output logic                        cmd_valid,
  input  logic                        cmd_ready,
  output logic [ADDR_W-1:0]           cmd_x_base,
  output logic [ADDR_W-1:0]           cmd_w_base,
  output logic [ADDR_W-1:0]           cmd_bias_addr,
  output logic [ADDR_W-1:0]           cmd_y_base,
  output logic [ADDR_W-1:0]           cmd_y_stride,
  output logic [M_W-1:0]              cmd_m,
  output logic [N_W-1:0]              cmd_n,
  output logic                        cmd_first_k,
  output logic                        cmd_last_k,
  output logic [dnn_pkg::SCALE_W-1:0] cmd_scale,
  output logic [dnn_pkg::SHIFT_W-1:0] cmd_shift,
  output logic                        cmd_relu,
  input  logic                        dp_done      // datapath finished the pass (one-cycle pulse)
);

  typedef enum logic [1:0] {S_IDLE, S_ISSUE, S_WAIT} state_t;
  state_t state;

  // loop counters and their limits
  logic [DIM_W-1:0]  kt, nt, kt_last, nt_last;
  logic [DIM_W-1:0]  n_left;        // columns of N not yet covered by earlier N tiles
  logic [M_W-1:0]    m;

  // running addresses for the current pass
  logic [ADDR_W-1:0] x_base;        // cfg_x_base, kept for the kt wrap
  logic [ADDR_W-1:0] x_tile;        // x_base + kt*M
  logic [ADDR_W-1:0] w_tile;        // w_base + (nt*KT + kt)*ROWS
  logic [ADDR_W-1:0] b_addr;        // b_base + nt
  logic [ADDR_W-1:0] y_col;         // y_base + nt

  wire last_kt = (kt == kt_last);
  wire last_nt = (nt == nt_last);

  // The command fields come straight from registers that only change in S_WAIT,
  // so they stay stable while cmd_valid waits for cmd_ready.
  assign cmd_valid     = (state == S_ISSUE);
  assign cmd_x_base    = x_tile;
  assign cmd_w_base    = w_tile;
  assign cmd_bias_addr = b_addr;
  assign cmd_y_base    = y_col;
  assign cmd_y_stride  = ADDR_W'(nt_last) + 1'b1;   // NT
  assign cmd_m         = m;
  assign cmd_n         = (n_left >= DIM_W'(COLS)) ? N_W'(COLS) : N_W'(n_left);
  assign cmd_first_k   = (kt == '0);
  assign cmd_last_k    = last_kt;
  assign busy          = (state != S_IDLE);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state   <= S_IDLE;
      done    <= 1'b0;
      kt      <= '0;  nt      <= '0;
      kt_last <= '0;  nt_last <= '0;
      n_left  <= '0;  m       <= '0;
      x_base  <= '0;  x_tile  <= '0;  w_tile <= '0;
      b_addr  <= '0;  y_col   <= '0;
      cmd_scale <= '0;  cmd_shift <= '0;  cmd_relu <= 1'b0;
    end else begin
      case (state)
        // latch the layer and point at tile (nt = 0, kt = 0)
        S_IDLE: if (start) begin
          done <= 1'b0;
          if (cfg_m == '0 || cfg_kt == '0 || cfg_nt == '0) begin
            done <= 1'b1;                                // empty layer: nothing to send
          end else begin
            m       <= cfg_m;
            kt_last <= cfg_kt - 1'b1;
            nt_last <= cfg_nt - 1'b1;
            n_left  <= cfg_n;
            kt      <= '0;
            nt      <= '0;
            x_base  <= cfg_x_base;
            x_tile  <= cfg_x_base;
            w_tile  <= cfg_w_base;
            b_addr  <= cfg_b_base;
            y_col   <= cfg_y_base;
            cmd_scale <= cfg_scale;
            cmd_shift <= cfg_shift;
            cmd_relu  <= cfg_relu;
            state   <= S_ISSUE;
          end
        end

        // hold the command until the datapath takes it
        S_ISSUE: if (cmd_ready) state <= S_WAIT;

        // wait for the pass to finish, then step to the next (nt, kt)
        S_WAIT: if (dp_done) begin
          w_tile <= w_tile + ADDR_W'(ROWS);
          if (!last_kt) begin                            // next K tile of the same N tile
            kt     <= kt + 1'b1;
            x_tile <= x_tile + ADDR_W'(m);
            state  <= S_ISSUE;
          end else if (!last_nt) begin                   // kt wraps: next N tile
            kt     <= '0;
            nt     <= nt + 1'b1;
            x_tile <= x_base;
            b_addr <= b_addr + 1'b1;
            y_col  <= y_col + 1'b1;
            n_left <= n_left - DIM_W'(COLS);
            state  <= S_ISSUE;
          end else begin                                 // last tile done
            done   <= 1'b1;
            state  <= S_IDLE;
          end
        end

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule : tile_ctrl
