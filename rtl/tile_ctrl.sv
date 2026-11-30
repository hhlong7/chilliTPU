// tile_ctrl.sv - runs one layer on the array: N tiles outer, K tiles inner (D3), all M rows per tile.
//
// Per tile: load 12 weight rows into the shadow registers (bottom row first), wait
// until the previous tile has left the array, pulse w_swap, then stream the M rows
// of X into skew_buf with a tag for accum_mem. Software zero-pads X/W/bias to whole
// tiles, so this module never handles a partial tile.
//
// Buffer layout (one word = one 12-lane row, KT = ceil(K/12), NT = ceil(N/12)):
//   X    x_base + m*KT + kt              W    w_base + (nt*KT + kt)*ROWS + r
//   bias b_base + nt                     Y    y_base + m*NT + nt
//   accum_mem row m of this layer: acc_base + m
//
// en is the datapath's global advance (low = stall). It is an input: this module
// issues X rows and counts the drain only on en cycles, but never drives en itself.
// Weight loads ignore en (they only touch the shadow registers).
//
// Rules: synthesizable only, no initial blocks or delays, explicit reset.
// Exception: x_rd_en is gated combinationally by en, so no X read is issued during
// a stall (the BRAM would overwrite the word skew_buf has not taken yet).

// A layer computes Y = X·W, which is usually bigger than the 12×12 array. 
// tile_ctrl walks through it one 12×12 weight tile at a time:

// for nt in 0..NT-1:            ← which 12 output columns
//   for kt in 0..KT-1:          ← which 12-wide slice of K
//     load W tile (nt,kt) into the shadow weights
//     wait for the drain, swap
//     stream all M rows of X slice kt through the array

//               ┌──────────── tile_ctrl   ────────────┐
//  start, cfg ─►│ IDLE → LOAD → WAIT → STREAM ─┐      │──► w_rd_en/addr  → W bram ─► w_in
//               │          ▲                    │     │──► w_load, w_swap, mul_en  → array
//               │          └── next tile ───────┘     │──► x_rd_en/addr  → X bram ─► skew_buf
//               │                     └─► FINISH      │──► feed_* tag (aligned with X data)
//  en ─────────►│  drain_cnt, rows_expected/done      │
//  y_row_done ─►│                                     │──► busy, done
//               └─────────────────────────────────────┘


// Job: compute Y = X * W + bias, one 12x12 weight tile at a time.
//      X rows stream through the array, the weights sit still in the PEs.

// CONFIG (latched when start is high in IDLE)
//   m_last  = M - 1          (rows of X, streamed, never tiled)
//   kt_last = KT - 1         (KT = ceil(K / 12), set by firmware)
//   nt_last = NT - 1         (NT = ceil(N / 12), set by firmware)
//   start at tile (nt=0, kt=0), point at the first weight tile, go to LOAD

// LOAD  (12 cycles, ignores en)
//   read one weight word per cycle, bottom row first (r = 11 down to 0)
//   each word shifts into the shadow registers one cycle later (w_load)
//   active weights are untouched, so the previous tile can still be running
//   after the last read, go to WAIT

// WAIT
//   stay until BOTH are true:
//     drain_cnt == 0   (the previous tile has fully left the array)
//     w_load == 0      (the last weight row has landed in the shadows)
//   then pulse w_swap (shadow -> active in every PE at once),
//   reset m to 0, point X, Y and accum addresses at row 0, go to STREAM

// STREAM  (one X row per cycle, only when en is high)
//   read X word at x_addr, tag it:
//     first = (kt == 0)        start this accumulator row from 0
//     last  = (kt == kt_last)  sum is complete, emit it
//   step the addresses: x_addr += KT, y_addr += NT, acc_addr += 1, m += 1
//   if this was the last K tile, count the row in rows_expected
//   on the last row of the tile:
//     start drain_cnt at ROWS + COLS
//     if this was the last tile: go to FINISH
//     otherwise advance the loops: kt++ first,
//       and when kt wraps: kt = 0, nt++, bias address++
//     weight pointer += 12, back to LOAD

// FINISH
//   wait until rows_done == rows_expected (every Y row actually written)
//   then busy = 0, done = 1, back to IDLE
module tile_ctrl
#(
  parameter int ROWS = dnn_pkg::ROWS,
  parameter int COLS = dnn_pkg::COLS,
  parameter int DIM_W  = 16,    // M, KT, NT
  parameter int BUF_AW = 12,    // X / W / bias / Y buffer address width
  parameter int ACC_AW = 10     // accum_mem address width
) (
  input  logic clk,
  input  logic rst_n,

  // layer config, sampled when start is high in IDLE (all counts must be >= 1)
  input  logic              start,
  input  logic [DIM_W-1:0]  cfg_m,
  input  logic [DIM_W-1:0]  cfg_kt,
  input  logic [DIM_W-1:0]  cfg_nt,
  input  logic [BUF_AW-1:0] cfg_x_base,
  input  logic [BUF_AW-1:0] cfg_w_base,
  input  logic [BUF_AW-1:0] cfg_b_base,
  input  logic [BUF_AW-1:0] cfg_y_base,
  input  logic [ACC_AW-1:0] cfg_acc_base,
  input  logic [COLS-1:0]   cfg_col_mask,    // columns this layer owns (M2: all ones)
  output logic              busy,
  output logic              done,            // high from the end of a layer until the next start

  // global advance from the datapath
  input  logic              en,

  // weight buffer and the array's weight chain
  output logic              w_rd_en,
  output logic [BUF_AW-1:0] w_rd_addr,
  output logic              w_load,          // aligned with the W buffer's rd_data
  output logic              w_swap,
  output logic [COLS-1:0]   mul_en,

  // X buffer and the feed tag (the tag is aligned with the X buffer's rd_data)
  output logic              x_rd_en,
  output logic [BUF_AW-1:0] x_rd_addr,
  output logic              feed_valid,
  output logic              feed_first,      // first K tile: accum_mem starts from 0
  output logic              feed_last,       // last K tile: accum_mem emits the row
  output logic [ACC_AW-1:0] feed_acc_addr,
  output logic [BUF_AW-1:0] feed_b_addr,
  output logic [BUF_AW-1:0] feed_y_addr,

  // one pulse per finished Y row (from the datapath's output side)
  input  logic              y_row_done
);

// There are five groups of ports:

// Config and status (from Carter's axil_regs):
// Tile counts, not sizes: cfg_kt and cfg_nt are ⌈K/12⌉ and ⌈N/12⌉, worked out by firmware.
// cfg_col_mask: goes straight to mul_en. In M2 it's all ones; part_ctrl uses it later.

// en: the datapath stalls the whole pipeline with it, and tile_ctrl only obeys it.

// Weight side:
// w_rd_* reads the W buffer.
// w_load shifts the word into the array's shadow registers.
// w_swap copies shadow → active in every PE at once.

// X side and tag: x_rd_* reads X. The feed_* tag travels with each row and carries:
// first: start this accumulator row from 0.
// last: the sum is complete, so emit it.
// Three addresses: where the partial sum, bias and Y row go.

// y_row_done: a pulse from the output side each time a Y row has actually been written.

  // Drain before w_swap, in en cycles after the last X read of a tile. The swap lands in
  // the PEs 2 cycles after drain_cnt reaches 0 (S_WAIT, then the w_swap register), so
  // ROWS+COLS-2 is the exact minimum (the end-to-end test fails at ROWS+COLS-3). We use
  // ROWS+COLS: 2 cycles of margin in case the datapath adds a register on the X path.
  localparam int DRAIN   = ROWS + COLS;
  localparam int DRAIN_W = $clog2(DRAIN + 1);
  localparam int ROW_W   = $clog2(ROWS);

  typedef enum logic [2:0] {S_IDLE, S_LOAD, S_WAIT, S_STREAM, S_FINISH} state_t;
  state_t state;

//   DRAIN is how long to wait after the last X row before the new weights can go active.

// Why wait: that row moves diagonally (one row step down, one column step across per cycle), so the bottom-right PE still needs the old weights about 22 cycles later.
// Exact minimum: measured at 22 (ROWS+COLS−2); 21 fails.
// Margin: 24 keeps 2 spare cycles, which costs 2 cycles per tile.

// DRAIN_W and ROW_W are just the bit widths needed to count to DRAIN and to ROWS−1.

  // latched config
  logic [DIM_W-1:0]  m_last, kt_last, nt_last;
  logic [BUF_AW-1:0] kt_stride, nt_stride;   // KT and NT as address strides
  logic [BUF_AW-1:0] x_base, y_base;
  logic [ACC_AW-1:0] acc_base;

  // loop counters and running addresses
  logic [DIM_W-1:0]   m, kt, nt;
  logic [ROW_W-1:0]   r;                // weight row being loaded (ROWS-1 down to 0)
  logic [BUF_AW-1:0]  w_tile;           // first word of the current weight tile
  logic [BUF_AW-1:0]  x_addr, y_addr, b_addr;
  logic [ACC_AW-1:0]  acc_addr;
  logic [DRAIN_W-1:0] drain_cnt;
  logic [2*DIM_W-1:0] rows_expected, rows_done;

  logic last_row, last_tile;
  assign last_row  = (m == m_last);
  assign last_tile = (kt == kt_last) && (nt == nt_last);

  // buffer read ports
  assign w_rd_en   = (state == S_LOAD);
  assign w_rd_addr = w_tile + BUF_AW'(r);
  assign x_rd_en   = (state == S_STREAM) && en;
  assign x_rd_addr = x_addr;

// w_rd_addr = w_tile + r, with r counting 11 down to 0. This loads the bottom row first.

// How the chain works: weights enter at the top of each column and shift down one row per w_load.
// Result: the first word read ends up in row 11 after 12 shifts. Top-row-first would put the matrix in upside down; that was planted bug #1.

// x_rd_en includes && en. This is the one deliberate combinational gate.

// During a stall, the word read on the previous cycle is still waiting on the BRAM output for skew_buf.
// Reading again would replace it with the next row, and that row would be lost.

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state <= S_IDLE;
      busy <= 1'b0;  done <= 1'b0;
      w_load <= 1'b0;  w_swap <= 1'b0;  mul_en <= '0;
      m_last <= '0;  kt_last <= '0;  nt_last <= '0;  kt_stride <= '0;  nt_stride <= '0;
      x_base <= '0;  y_base <= '0;  acc_base <= '0;
      m <= '0;  kt <= '0;  nt <= '0;  r <= '0;
      w_tile <= '0;  x_addr <= '0;  y_addr <= '0;  b_addr <= '0;  acc_addr <= '0;
      drain_cnt <= '0;  rows_expected <= '0;  rows_done <= '0;
    end else begin
      w_load <= w_rd_en;     // W data arrives one cycle after the read
      w_swap <= 1'b0;

      // drain counter: counts en cycles since the last row of a tile was issued
      if (x_rd_en && last_row)         drain_cnt <= DRAIN_W'(DRAIN);
      else if (en && drain_cnt != '0)  drain_cnt <= drain_cnt - 1'b1;

      if (y_row_done) rows_done <= rows_done + 1'b1;
      case (state)
        S_IDLE: if (start) begin
          done <= 1'b0;
          if (cfg_m == '0 || cfg_kt == '0 || cfg_nt == '0) begin
            done <= 1'b1;                          // nothing to do
          end else begin
            busy     <= 1'b1;
            m_last   <= cfg_m - 1'b1;
            kt_last  <= cfg_kt - 1'b1;
            nt_last  <= cfg_nt - 1'b1;
            kt_stride <= BUF_AW'(cfg_kt);
            nt_stride <= BUF_AW'(cfg_nt);
            x_base   <= cfg_x_base;
            y_base   <= cfg_y_base;
            acc_base <= cfg_acc_base;
            mul_en   <= cfg_col_mask;
            kt <= '0;  nt <= '0;
            w_tile <= cfg_w_base;
            b_addr <= cfg_b_base;
            r      <= ROW_W'(ROWS - 1);
            rows_expected <= '0;  rows_done <= '0;
            state  <= S_LOAD;
          end
        end
        
        // ROWS weight reads, bottom row first; the previous tile may still be streaming
        S_LOAD: begin
          if (r == '0) state <= S_WAIT;
          else         r <= r - 1'b1;
        end

// 12 cycles, one read per cycle. Part 6 issues the reads whenever the state is LOAD.

// LOAD doesn't wait for en. That's the point of the shadow registers:

// Tile n+1's weights load into the shadows while tile n is still computing with the active weights.
// The load is hidden behind the drain instead of adding 12 cycles per tile.

        // swap only after the previous tile has left the array (and the last w_load landed)
        S_WAIT: if (drain_cnt == '0 && !w_load) begin
          w_swap   <= 1'b1;
          m        <= '0;
          x_addr   <= x_base + BUF_AW'(kt);
          y_addr   <= y_base + BUF_AW'(nt);
          acc_addr <= acc_base;
          state    <= S_STREAM;
        end

// Two conditions must both hold before the swap:

// drain_cnt == 0: the previous tile has completely left the array. Planted bug #5 skipped this check.
// !w_load: the 12th weight row (read on LOAD's last cycle) has actually been shifted in.

// It then points the addresses at row 0 of this tile:

// X: starts at x_base + kt, which is column block kt of row 0.
// Y: starts at y_base + nt.
// Accum: starts at acc_base.

        // one X row per en cycle
        S_STREAM: if (en) begin
          if (kt == kt_last) rows_expected <= rows_expected + 1'b1;
          m        <= m + 1'b1;
          x_addr   <= x_addr + kt_stride;
          y_addr   <= y_addr + nt_stride;
          acc_addr <= acc_addr + 1'b1;
          if (last_row) begin
            if (last_tile) begin
              state <= S_FINISH;
            end else begin
              if (kt == kt_last) begin kt <= '0; nt <= nt + 1'b1; b_addr <= b_addr + 1'b1; end
              else                     kt <= kt + 1'b1;
              w_tile <= w_tile + BUF_AW'(ROWS);
              r      <= ROW_W'(ROWS - 1);
              state  <= S_LOAD;
            end
          end
        end

// Each en cycle one row is issued (Part 6 issues the read), and the addresses move to the next row:

// X steps by KT and Y steps by NT, because both are stored row-major with KT or NT words per row (Part 1). Stepping by 1 was planted bug #4.
// Accum steps by 1: one accumulator row per X row.
// rows_expected counts only rows from the last K tile, since only those produce a Y row.

// At the last row of a tile:

// Last tile of the layer: go to FINISH.
// Otherwise: advance the loops. K is the inner loop, so kt goes up first. When kt wraps, nt goes up and the bias moves to the next N tile.
// Weights: w_tile += 12, because the W layout is (nt*KT + kt)*12 and the tiles are visited in exactly that order.
// Next tile: back to LOAD with r = 11.

        // wait until every output row of the layer has been written
        S_FINISH: if (rows_done == rows_expected) begin
          busy  <= 1'b0;
          done  <= 1'b1;
          state <= S_IDLE;
        end

        default: state <= S_IDLE;
      endcase
    end
  end

  // feed tag: registered on en, so it lines up with the X word the read just fetched
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      feed_valid <= 1'b0;  feed_first <= 1'b0;  feed_last <= 1'b0;
      feed_acc_addr <= '0;  feed_b_addr <= '0;  feed_y_addr <= '0;
    end else if (en) begin
      feed_valid <= x_rd_en;
      if (x_rd_en) begin
        feed_first    <= (kt == '0);
        feed_last     <= (kt == kt_last);
        feed_acc_addr <= acc_addr;
        feed_b_addr   <= b_addr;
        feed_y_addr   <= y_addr;
      end
    end
  end

// FINISH waits until the output side has written every Y row. So done means "the result is in the Y buffer", which is what firmware actually needs, not just "the last X row went in". default is a safety net in case the state register is ever corrupted.

// The feed tag:

// Timing: registered from the same signals as the X read, so it shows up on the same cycle as the X word from the BRAM. The datapath delays the word and the tag together.
// Updates only on en: during a stall the tag stays still, just like the BRAM output.
// first (kt == 0): this row starts a new sum.
// last (kt == kt_last): the sum is complete, so accum_mem should emit it. Getting this wrong was planted bug #3.


// example:
// IDLE  start ─► LOAD  r=11..0 (12 cyc) ─► WAIT ─► swap ─► STREAM m=0,1,2 (kt=0, first=1)
//              ─► LOAD (next weights load while tile 0 drains) ─► WAIT (until drain_cnt=0)
//              ─► swap ─► STREAM m=0,1,2 (kt=1, last=1, rows_expected=3)
//              ─► FINISH (until 3 y_row_done pulses) ─► IDLE, done=1

endmodule : tile_ctrl
