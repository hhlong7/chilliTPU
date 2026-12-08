// systolic_array.sv - ROWS x COLS grid of weight-stationary PEs.
// Rows reduce K; columns produce N. Activations move right; weights,
// partial sums, and Mul_En move down.
//
// Activation bank b injects its row vector at column b when enabled.
// One packed weight beat carries one word per column, and one
// packed activation beat carries one word per row of the selected bank. Word
// zero is in the low bits. Each beat transfers atomically on ready && valid.
//
// A single tile across all columns enables only bank 0.
// Counting its first PE advance as 0, the same sample reaches PE (r,c) at
// r + c - head advances. Bottom results are staggered by c - head.
//
// All datapath PEs and row skew stages share en. Weight loading ignores en.
// Send ROWS weight beats bottom row first for the columns being loaded.
// The final weight transfer closes the activation feed. Completed columns
// switch to their shadow weights once that beat has shifted and previously
// accepted activations have drained. Send a replacement tile's final weight
// beat after the last activation for the current tile has transferred.

module systolic_array #(
  parameter int ROWS   = 12,
  parameter int COLS   = 12,
  parameter int DATA_W = 32,
  // Keep at least 32 bits, with room for a full product from each row.
  parameter int PSUM_W = (2 * DATA_W + $clog2(ROWS) > 32) ? 2 * DATA_W + $clog2(ROWS) : 32,
  parameter int COL_IDX_W = $clog2(COLS)
) (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      en,

  input  logic [COLS-1:0]           mul_en_in,
  output logic signed [PSUM_W-1:0]  psum_out [0:COLS-1],

  // Accept the entire beat when all ingress buffers are empty and each
  // enabled column has room in its shadow tile.
  input  logic [COLS*DATA_W-1:0]    w_in,
  input  logic [COLS-1:0]           w_feed_en,
  input  logic                      w_valid,
  output logic                      w_ready,

  // COLS sets the bank count and ROWS sets the activation words per bank.
  // a_feed_en[b] makes column b a partition head. Keep the enable mask
  // stable until its activations have drained.
  // Hold a_bank with a_feed until a_valid && a_ready transfers the beat.
  input  logic [COLS-1:0]           a_feed_en,
  input  logic [COL_IDX_W-1:0]       a_bank,
  input  logic [ROWS*DATA_W-1:0]    a_feed,
  input  logic                      a_valid,
  output logic                      a_ready
);

  if (ROWS < 1 || COLS < 2) begin : g_invalid_geometry
    $error("systolic_array: requires at least one row and two columns");
  end

  // Include the boundary at index zero and the output after the last PE.
  logic signed [DATA_W-1:0] a_link [0:ROWS-1][0:COLS];
  logic signed [DATA_W-1:0] w_link [0:ROWS][0:COLS-1];
  logic signed [PSUM_W-1:0] p_link [0:ROWS][0:COLS-1];
  logic                    m_link [0:ROWS][0:COLS-1];
  logic signed [DATA_W-1:0] a_pe_in [0:ROWS-1][0:COLS-1];
  logic [COLS-1:0]          w_pending, w_last_slot, w_full, w_activate, w_active_cols;
  logic                    w_take, a_take, finish_load, switch_pending;

  localparam int COUNT_W = $clog2(ROWS + 1);
  localparam logic [COUNT_W-1:0] TILE_ROWS = COUNT_W'(ROWS);
  localparam logic [COUNT_W-1:0] LAST_ROW = COUNT_W'(ROWS - 1);
  localparam int DRAIN_STEPS = ROWS + COLS - 2;
  localparam int DRAIN_W = $clog2(DRAIN_STEPS + 1);
  logic [DRAIN_W-1:0] drain_remaining;

  logic [COLS-1:0] a_pending, bank_selected;
  wire a_valid_link [0:COLS-1];
  assign a_valid_link[0] = 1'b0;

  assign w_ready = rst_n && (|w_feed_en) && !(|w_pending) && !(|w_full);
  assign w_take = w_ready && w_valid;
  assign finish_load = w_take && (|(w_feed_en & w_last_slot));
  assign switch_pending = (|w_full) || (|(w_pending & w_last_slot));
  // Hold the activation FIFO during a switch and until the enabled columns
  // have active weights. The pipeline still advances to drain accepted beats.
  assign a_ready = rst_n && (|bank_selected) && !(|a_pending) &&
                   (|w_active_cols) && !(|(mul_en_in & ~w_active_cols)) &&
                   !finish_load && !switch_pending;
  assign a_take = a_ready && a_valid;
  assign w_activate = (!(|a_pending) && !(|drain_remaining)) ? w_full : '0;

  // Count enabled advances after a vector starts entering the PEs.
  // The longest path is from the top-left PE to the bottom-right PE.
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      drain_remaining <= '0;
      w_active_cols <= '0;
    end else begin
      w_active_cols <= w_active_cols | w_activate;
      if (en) begin
        if (|a_pending)            drain_remaining <= DRAIN_W'(DRAIN_STEPS);
        else if (|drain_remaining) drain_remaining <= drain_remaining - 1'b1;
      end
    end
  end

  generate
    // One ingress register per column feeding its ROWS shadow weights.
    for (genvar c = 0; c < COLS; c++) begin : g_weight_buffers
      logic [COUNT_W-1:0] loaded;
      logic capture;
      logic signed [DATA_W-1:0] weight_q;

      assign capture = w_take && w_feed_en[c];
      assign w_last_slot[c] = (loaded == LAST_ROW);
      assign w_full[c] = (loaded == TILE_ROWS);
      assign w_link[0][c] = weight_q;

      always_ff @(posedge clk) begin
        if (!rst_n) begin
          loaded <= '0;
          w_pending[c] <= 1'b0;
        end else begin
          w_pending[c] <= capture;
          if (capture)           weight_q <= w_in[c*DATA_W +: DATA_W];
          if (w_activate[c])     loaded <= '0;
          else if (w_pending[c]) loaded <= loaded + 1'b1;
        end
      end
    end
  endgenerate

  generate
    for (genvar r = 0; r < ROWS; r++) begin : g_west_edge
      assign a_link[r][0] = '0;
    end

    // One activation bank with ROWS words at each possible partition head.
    for (genvar c = 0; c < COLS; c++) begin : g_activation_buffers
      logic capture, beat_valid;
      assign bank_selected[c] = a_feed_en[c] && (a_bank == COL_IDX_W'(c));
      assign capture = a_take && bank_selected[c];

      // A beat can arrive during a stall. Its slot opens after it enters
      // the skew pipeline on an enabled clock.
      always_ff @(posedge clk) begin
        if (!rst_n || !a_feed_en[c]) a_pending[c] <= 1'b0;
        else if (capture || en)      a_pending[c] <= capture;
      end

      // At a partition head, both data and valid come from the local bank.
      // Other columns forward the stream from the previous column.
      assign beat_valid = a_feed_en[c] ? a_pending[c] : a_valid_link[c];
      if (c < COLS-1) begin : g_forward_valid
        logic valid_q;
        always_ff @(posedge clk) begin
          if (!rst_n)  valid_q <= 1'b0;
          else if (en) valid_q <= beat_valid;
        end
        assign a_valid_link[c+1] = valid_q;
      end
      assign m_link[0][c] = mul_en_in[c] && beat_valid;

      for (genvar r = 0; r < ROWS; r++) begin : g_row
        logic signed [DATA_W-1:0] data_q;
        wire signed [DATA_W-1:0] skew [0:r];
        always_ff @(posedge clk) begin
          if (capture) data_q <= a_feed[r*DATA_W +: DATA_W];
        end
        assign skew[0] = a_pending[c] ? data_q : '0;

        // Row r has r skew registers after its ingress register.
        for (genvar stage = 1; stage <= r; stage++) begin : g_delay
          logic signed [DATA_W-1:0] delayed;
          always_ff @(posedge clk) begin
            if (!rst_n || !a_feed_en[c]) delayed <= '0;
            else if (en)                delayed <= skew[stage-1];
          end
          assign skew[stage] = delayed;
        end
        assign a_pe_in[r][c] = a_feed_en[c] ? skew[r] : a_link[r][c];
      end
    end
  endgenerate

  for (genvar j = 0; j < COLS; j++) begin : col_boundary
    logic unused_column_end;
    assign unused_column_end = &{w_link[ROWS][j], m_link[ROWS][j]};
    assign p_link[0][j] = '0;
    assign psum_out[j] = p_link[ROWS][j];
  end

  for (genvar i = 0; i < ROWS; i++) begin : row_loop
    logic unused_row_end;
    assign unused_row_end = &a_link[i][COLS];

    for (genvar j = 0; j < COLS; j++) begin : col_loop
      pe #(
        .DATA_W(DATA_W),
        .PSUM_W(PSUM_W)
      ) pe_inst (
        .clk(clk),
        .rst_n(rst_n),
        .en(en),
        .w_load(w_pending[j]),
        .w_swap(w_activate[j]),
        .w_in(w_link[i][j]),
        .w_out(w_link[i+1][j]),
        .a_in(a_pe_in[i][j]),
        .a_out(a_link[i][j+1]),
        .mul_en_in(m_link[i][j]),
        .mul_en_out(m_link[i+1][j]),
        .psum_in(p_link[i][j]),
        .psum_out(p_link[i+1][j])
      );
    end
  end

endmodule : systolic_array
