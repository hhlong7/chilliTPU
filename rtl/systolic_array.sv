// systolic_array.sv - ROWS x COLS grid of weight-stationary PEs.
// Rows reduce K; columns produce N. Activations move right; weights,
// partial sums, and Mul_En move down.
//
// A packed activation beat carries one INT8 per row and a packed weight beat
// carries one INT8 per column. Lane zero is in the low bits. Wider lanes
// carry the operand in their low byte. Each beat transfers on a rising
// edge with its ready && valid high.
//
// Counting its first PE advance as 0, the same sample reaches PE (r,c) at
// r + c advances. Bottom results are staggered by column index and saturate
// to the signed output range after accumulation.
//
// All datapath PEs and row skew stages share en. Weight loading ignores en.
// Send ROWS weight beats bottom row first. The final weight transfer closes
// the activation feed. The array switches to the shadow weights after that
// beat has shifted and accepted activations have drained. Send a replacement
// tile's final weight beat after the last activation for the current tile
// has transferred.

module systolic_array #(
  parameter int ROWS   = 12,
  parameter int COLS   = 12,
  parameter int DATA_W = 8,  // FIFO lane width
  parameter int PSUM_W = 8   // Column output width
) (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      en,

  // Activation FIFO. The input registers can accept a beat during a stall.
  input  logic [ROWS*DATA_W-1:0]    a_feed,
  input  logic                      a_valid,
  output logic                      a_ready,

  // Weight FIFO. One beat feeds all columns of the shadow tile.
  input  logic [COLS*DATA_W-1:0]    w_in,
  input  logic                      w_valid,
  output logic                      w_ready,

  output logic signed [PSUM_W-1:0]  psum_out [0:COLS-1]
);

  if (ROWS < 1 || COLS < 1) begin : g_invalid_geometry
    $error("systolic_array: ROWS and COLS must both be positive");
  end

  localparam int OPERAND_W = 8;
  localparam int ACCUM_W = 2 * OPERAND_W + $clog2(ROWS);

  // Include the boundary at index zero and the output after the last PE.
  logic signed [OPERAND_W-1:0] a_link [0:ROWS-1][0:COLS];
  logic signed [OPERAND_W-1:0] w_link [0:ROWS][0:COLS-1];
  logic signed [ACCUM_W-1:0] p_link [0:ROWS][0:COLS-1];
  logic                    m_link [0:ROWS][0:COLS-1];
  logic                    w_pending, w_last_slot, w_full, w_activate, w_active;
  logic                    w_take, a_take, a_pending, switch_pending;

  localparam int COUNT_W = $clog2(ROWS + 1);
  localparam logic [COUNT_W-1:0] TILE_ROWS = COUNT_W'(ROWS);
  localparam logic [COUNT_W-1:0] LAST_ROW = COUNT_W'(ROWS - 1);
  localparam int DRAIN_STEPS = ROWS + COLS - 2;
  localparam int DRAIN_W = $clog2(ROWS + COLS);
  logic [COUNT_W-1:0] weights_loaded;
  logic [DRAIN_W-1:0] drain_remaining;

  wire a_valid_link [0:COLS-1];
  assign a_valid_link[0] = a_pending;

  assign w_last_slot = (weights_loaded == LAST_ROW);
  assign w_full = (weights_loaded == TILE_ROWS);
  assign w_ready = rst_n && !w_pending && !w_full;
  assign w_take = w_ready && w_valid;
  assign switch_pending = w_full || (w_last_slot && (w_take || w_pending));
  // Hold the activation FIFO before the first tile and during a switch.
  // The pipeline still advances to drain accepted beats.
  assign a_ready = rst_n && w_active && !a_pending && !switch_pending;
  assign a_take = a_ready && a_valid;
  assign w_activate = w_full && !a_pending && !(|drain_remaining);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      w_pending <= 1'b0;
      weights_loaded <= '0;
      w_active <= 1'b0;
      a_pending <= 1'b0;
      drain_remaining <= '0;
    end else begin
      w_pending <= w_take;
      if (w_activate) begin
        weights_loaded <= '0;
        w_active <= 1'b1;
      end else if (w_pending) begin
        weights_loaded <= weights_loaded + 1'b1;
      end

      if (a_take || en) a_pending <= a_take;

      // Count enabled advances from first injection to the bottom-right PE.
      if (en) begin
        if (a_pending)             drain_remaining <= DRAIN_W'(DRAIN_STEPS);
        else if (|drain_remaining) drain_remaining <= drain_remaining - 1'b1;
      end
    end
  end

  generate
    // One ingress register per column feeding its ROWS shadow weights.
    for (genvar c = 0; c < COLS; c++) begin : g_weight_buffers
      logic signed [OPERAND_W-1:0] weight_q;

      assign w_link[0][c] = weight_q;
      always_ff @(posedge clk) begin
        if (w_take) weight_q <= OPERAND_W'($signed(w_in[c*DATA_W +: DATA_W]));
      end
    end
  endgenerate

  generate
    // Capture the FIFO beat together, then delay row r by r enabled advances.
    for (genvar r = 0; r < ROWS; r++) begin : g_activation_buffers
      logic signed [OPERAND_W-1:0] activation_q;
      wire signed [OPERAND_W-1:0] skew [0:r];

      always_ff @(posedge clk) begin
        if (a_take) activation_q <= OPERAND_W'($signed(a_feed[r*DATA_W +: DATA_W]));
      end
      assign skew[0] = a_pending ? activation_q : '0;

      for (genvar stage = 1; stage <= r; stage++) begin : g_delay
        logic signed [OPERAND_W-1:0] delayed;
        always_ff @(posedge clk) begin
          if (!rst_n)  delayed <= '0;
          else if (en) delayed <= skew[stage-1];
        end
        assign skew[stage] = delayed;
      end
      assign a_link[r][0] = skew[r];
    end

    // Follow the activation wavefront across columns to gate the MACs.
    for (genvar c = 1; c < COLS; c++) begin : g_forward_valid
      logic valid_q;
      always_ff @(posedge clk) begin
        if (!rst_n)  valid_q <= 1'b0;
        else if (en) valid_q <= a_valid_link[c-1];
      end
      assign a_valid_link[c] = valid_q;
    end
  endgenerate

  for (genvar j = 0; j < COLS; j++) begin : col_boundary
    logic unused_column_end;
    assign unused_column_end = &{w_link[ROWS][j], m_link[ROWS][j]};
    assign p_link[0][j] = '0;
    assign m_link[0][j] = a_valid_link[j];

    // Saturate the completed sum so large products can cancel across rows.
    if (PSUM_W < ACCUM_W) begin : g_saturate_output
      localparam logic signed [PSUM_W-1:0] PSUM_MAX = {1'b0, {(PSUM_W-1){1'b1}}};
      localparam logic signed [PSUM_W-1:0] PSUM_MIN = ~PSUM_MAX;
      assign psum_out[j] = (p_link[ROWS][j] > ACCUM_W'(PSUM_MAX)) ? PSUM_MAX :
                           (p_link[ROWS][j] < ACCUM_W'(PSUM_MIN)) ? PSUM_MIN :
                           PSUM_W'(p_link[ROWS][j]);
    end else begin : g_full_output
      assign psum_out[j] = PSUM_W'(p_link[ROWS][j]);
    end
  end

  for (genvar i = 0; i < ROWS; i++) begin : row_loop
    logic unused_row_end;
    assign unused_row_end = &a_link[i][COLS];

    for (genvar j = 0; j < COLS; j++) begin : col_loop
      pe #(
        .DATA_W(OPERAND_W),
        .PSUM_W(ACCUM_W)
      ) pe_inst (
        .clk(clk),
        .rst_n(rst_n),
        .en(en),
        .w_load(w_pending),
        .w_swap(w_activate),
        .w_in(w_link[i][j]),
        .w_out(w_link[i+1][j]),
        .a_in(a_link[i][j]),
        .a_out(a_link[i][j+1]),
        .mul_en_in(m_link[i][j]),
        .mul_en_out(m_link[i+1][j]),
        .psum_in(p_link[i][j]),
        .psum_out(p_link[i+1][j])
      );
    end
  end

endmodule : systolic_array
