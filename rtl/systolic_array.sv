// systolic_array.sv - ROWS x COLS grid of weight-stationary PEs.
// Rows reduce K; columns produce N. Activations move right; weights,
// partial sums, and Mul_En move down.
//
// ACT_BANKS=0: supply row-skewed a_in and column-aligned mul_en_in. There is no
// boundary register. Shift weights with w_load and activate them with w_swap.
// ACT_BANKS>0: each enabled bank injects an unskewed row vector at its own
// partition head. Each column accepts weights independently into its shadow
// chain. A feed beat transfers on request && valid at a rising edge.
//
// A single tile across all columns uses one enabled bank at column 0.
// Counting its first PE advance as 0, the same sample reaches PE (r,c) at
// r + c - head advances. Bottom results are staggered by c - head, with
// mul_en_out marking the corresponding result in each column.
//
// All datapath PEs and row skew stages share en. Weight loading ignores en in
// both modes. Send weights bottom row first and commit after the active tile
// has drained. In buffered mode, commits are accepted only at w_tile_ready.

module systolic_array #(
  parameter int ROWS   = 12,
  parameter int COLS   = 12,
  parameter int DATA_W = 8,     // INT8 (dnn_pkg::DATA_W); 32 only for the buffered-feed experiment
  // Keep at least 32 bits, with room for a full product from each row.
  parameter int PSUM_W = (2 * DATA_W + $clog2(ROWS) > 32) ? 2 * DATA_W + $clog2(ROWS) : 32,
  parameter int ACT_BANKS = 0,  // 0 = direct feed (what datapath and dnn_core use); 12 = buffered feed
  localparam int BANK_PORTS = (ACT_BANKS > 0) ? ACT_BANKS : 1,
  localparam int COL_IDX_W = (COLS > 1) ? $clog2(COLS) : 1
) (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      en,

  input  logic                      w_load,
  input  logic                      w_swap,
  input  logic signed [DATA_W-1:0]  w_in  [0:COLS-1],
  output logic signed [DATA_W-1:0]  w_out [0:COLS-1],

  input  logic signed [DATA_W-1:0]  a_in  [0:ROWS-1],
  output logic signed [DATA_W-1:0]  a_out [0:ROWS-1],

  input  logic [COLS-1:0]           mul_en_in,
  output logic [COLS-1:0]           mul_en_out,
  output logic signed [PSUM_W-1:0]  psum_out [0:COLS-1],

  // Buffered weight feed uses the same per-column data on w_in. w_feed_en
  // permits requests. Each request reserves space for one weight of the tile.
  input  logic [COLS-1:0]           w_feed_en,
  input  logic [COLS-1:0]           w_valid,
  output logic [COLS-1:0]           w_request,
  output logic [COLS-1:0]           w_tile_ready,
  input  logic [COLS-1:0]           w_commit,

  // Enabled banks must have distinct, in-range start columns. Keep each
  // bank's assignment stable until its activation pipeline has drained.
  input  logic [BANK_PORTS-1:0]      a_feed_en,
  input  logic [BANK_PORTS-1:0][COL_IDX_W-1:0] a_start_col,
  input  logic [BANK_PORTS-1:0]      a_valid,
  input  logic signed [DATA_W-1:0]  a_feed [0:BANK_PORTS-1][0:ROWS-1],
  output logic [BANK_PORTS-1:0]      a_request
);

  if (ROWS < 1 || COLS < 1) begin : g_invalid_geometry
    $error("systolic_array: ROWS and COLS must both be positive");
  end
  if (ACT_BANKS < 0 || ACT_BANKS > COLS) begin : g_invalid_bank_count
    $error("systolic_array: ACT_BANKS must be between 0 and COLS");
  end

  // Include the boundary at index zero and the output after the last PE.
  logic signed [DATA_W-1:0] a_link [0:ROWS-1][0:COLS];
  logic signed [DATA_W-1:0] w_link [0:ROWS][0:COLS-1];
  logic signed [PSUM_W-1:0] p_link [0:ROWS][0:COLS-1];
  logic                    m_link [0:ROWS][0:COLS-1];
  logic signed [DATA_W-1:0] a_pe_in [0:ROWS-1][0:COLS-1];
  logic [COLS-1:0]          w_shift, w_activate;

  generate
    if (ACT_BANKS == 0) begin : g_direct_inputs
      logic unused_feed_controls;
      assign unused_feed_controls = &{w_feed_en, w_valid, w_commit,
                                      a_feed_en, a_start_col, a_valid};
      assign w_request = '0;
      assign w_tile_ready = '0;
      assign a_request = '0;
      assign w_shift = {COLS{w_load}};
      assign w_activate = {COLS{w_swap}};

      for (genvar c = 0; c < COLS; c++) begin : g_col
        assign w_link[0][c] = w_in[c];
        assign m_link[0][c] = mul_en_in[c];
      end
      for (genvar r = 0; r < ROWS; r++) begin : g_row
        logic unused_feed_data;
        assign unused_feed_data = &a_feed[0][r];
        assign a_link[r][0] = a_in[r];
        for (genvar c = 0; c < COLS; c++) begin : g_col
          assign a_pe_in[r][c] = a_link[r][c];
        end
      end
    end else begin : g_buffered_inputs
      localparam int COUNT_W = $clog2(ROWS + 1);
      localparam logic [COUNT_W-1:0] TILE_ROWS = COUNT_W'(ROWS);
      localparam logic [COUNT_W-1:0] LAST_ROW = COUNT_W'(ROWS - 1);

      logic unused_direct_controls;
      assign unused_direct_controls = &{w_load, w_swap};

      logic [ACT_BANKS-1:0] a_pending;
      logic bank_head [0:ACT_BANKS-1][0:COLS-1];
      logic signed [DATA_W-1:0] bank_skewed [0:ACT_BANKS-1][0:ROWS-1];
      logic a_valid_link [0:COLS-1];
      assign a_valid_link[0] = 1'b0;

      for (genvar b = 0; b < ACT_BANKS; b++) begin : g_bank
        logic bank_enabled;
        assign bank_enabled = a_feed_en[b] && (int'(a_start_col[b]) < COLS);
        // An empty bank can fill during a stall. On advance, a bank can
        // provide its current beat and accept the next one on the same edge.
        assign a_request[b] = rst_n && bank_enabled && (!a_pending[b] || en);

        always_ff @(posedge clk) begin
          if (!rst_n || !bank_enabled) a_pending[b] <= 1'b0;
          else if (a_request[b])      a_pending[b] <= a_valid[b];
        end

        for (genvar c = 0; c < COLS; c++) begin : g_head
          assign bank_head[b][c] = bank_enabled && (a_start_col[b] == COL_IDX_W'(c));
        end

        for (genvar r = 0; r < ROWS; r++) begin : g_row
          logic signed [DATA_W-1:0] data_q, beat;
          always_ff @(posedge clk) begin
            if (a_request[b] && a_valid[b]) data_q <= a_feed[b][r];
          end
          assign beat = a_pending[b] ? data_q : '0;

          if (r == 0) begin : g_no_skew
            assign bank_skewed[b][r] = beat;
          end else begin : g_skew
            logic signed [DATA_W-1:0] delay_q [0:r-1];
            always_ff @(posedge clk) begin
              if (!rst_n || !bank_enabled) begin
                for (int stage = 0; stage < r; stage++) delay_q[stage] <= '0;
              end else if (en) begin
                delay_q[0] <= beat;
                for (int stage = 1; stage < r; stage++) delay_q[stage] <= delay_q[stage-1];
              end
            end
            assign bank_skewed[b][r] = delay_q[r-1];
          end
        end
      end

      for (genvar r = 0; r < ROWS; r++) begin : g_west_edge
        logic unused_direct_data;
        assign unused_direct_data = &a_in[r];
        assign a_link[r][0] = '0;
      end

      for (genvar c = 0; c < COLS; c++) begin : g_col
        logic [COUNT_W-1:0] loaded;
        logic w_pending;
        logic signed [DATA_W-1:0] weight_q;
        logic beat_valid;

        assign w_tile_ready[c] = rst_n && (loaded == TILE_ROWS);
        assign w_activate[c] = w_commit[c] && w_tile_ready[c];
        assign w_shift[c] = w_pending;
        assign w_link[0][c] = weight_q;
        // A pending beat already owns the next shadow-chain slot.
        assign w_request[c] = rst_n && w_feed_en[c] &&
                              (w_activate[c] || (!w_tile_ready[c] &&
                               !(w_pending && loaded == LAST_ROW)));

        always_ff @(posedge clk) begin
          if (!rst_n) begin
            loaded <= '0;
            w_pending <= 1'b0;
          end else begin
            w_pending <= w_request[c] && w_valid[c];
            if (w_request[c] && w_valid[c]) weight_q <= w_in[c];
            if (w_activate[c])   loaded <= '0;
            else if (w_shift[c]) loaded <= loaded + 1'b1;
          end
        end

        // Every head replaces the activation stream and its valid token.
        // Elsewhere both travel one column per advance. Valid enters the
        // vertical Mul_En pipeline in step with the row-zero activation.
        always_comb begin
          beat_valid = a_valid_link[c];
          for (int b = 0; b < ACT_BANKS; b++)
            if (bank_head[b][c]) beat_valid = a_pending[b];
        end
        if (c < COLS-1) begin : g_forward_valid
          always_ff @(posedge clk) begin
            if (!rst_n)  a_valid_link[c+1] <= 1'b0;
            else if (en) a_valid_link[c+1] <= beat_valid;
          end
        end
        assign m_link[0][c] = mul_en_in[c] && beat_valid;

        for (genvar r = 0; r < ROWS; r++) begin : g_row
          always_comb begin
            a_pe_in[r][c] = a_link[r][c];
            for (int b = 0; b < ACT_BANKS; b++)
              if (bank_head[b][c]) a_pe_in[r][c] = bank_skewed[b][r];
          end
        end
      end
    end

    for (genvar j = 0; j < COLS; j++) begin : col_boundary
      assign w_out[j] = w_link[ROWS][j];
      assign p_link[0][j] = '0;
      assign psum_out[j] = p_link[ROWS][j];
      // The partition gate also excludes input bubbles in buffered mode.
      assign mul_en_out[j] = m_link[ROWS][j];
    end

    for (genvar i = 0; i < ROWS; i++) begin : row_loop
      assign a_out[i] = a_link[i][COLS];

      for (genvar j = 0; j < COLS; j++) begin : col_loop
        pe #(
          .DATA_W(DATA_W),
          .PSUM_W(PSUM_W)
        ) pe_inst (
          .clk(clk),
          .rst_n(rst_n),
          .en(en),
          .w_load(w_shift[j]),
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
  endgenerate

endmodule : systolic_array
