// systolic_array.sv - ROWS x COLS grid of weight-stationary PEs.
// Rows reduce K; columns produce N. Activations move right; weights,
// partial sums, and Mul_En move down.
//
// Columns are grouped into slices of SLICE_COLS. Each slice has its own en,
// w_load and w_swap, so two tenants can run on neighbouring slices without
// disturbing each other. All slices of one tenant must get the same controls.
// The default is one slice: the whole array shares one set of controls.
//
// feed_b[s] = 1 makes slice s take its activations from b_in. At 0, slice 0
// takes a_in and every other slice continues from the slice on its left. Set it
// only on the first slice of tenant B, and change it only when the slice is idle.
//
// The caller supplies row-skewed activations and column-aligned Mul_En;
// skew/deskew buffers handle stream handshakes outside this core. Each hop takes
// one enabled clock, with no extra boundary register.
//
// Load one weight per column on each w_load cycle, bottom row first. After
// ROWS loads, pulse w_swap once the previous computation has drained. Loading
// is independent of en and can fill shadow registers while active weights run.

module systolic_array #(
  parameter int ROWS   = dnn_pkg::ROWS,
  parameter int COLS   = dnn_pkg::COLS,
  parameter int DATA_W = dnn_pkg::DATA_W,
  parameter int PSUM_W = dnn_pkg::PSUM_W,
  parameter int SLICE_COLS = COLS,               // columns per slice
  localparam int SLICES    = COLS / SLICE_COLS
) (
  input  logic                      clk,
  input  logic                      rst_n,

  // one bit per slice
  input  logic [SLICES-1:0]         en,
  input  logic [SLICES-1:0]         w_load,
  input  logic [SLICES-1:0]         w_swap,
  input  logic [SLICES-1:0]         feed_b,

  input  logic signed [DATA_W-1:0]  w_in  [0:COLS-1],
  output logic signed [DATA_W-1:0]  w_out [0:COLS-1],

  input  logic signed [DATA_W-1:0]  a_in  [0:ROWS-1],   // tenant A feed, enters at slice 0
  input  logic signed [DATA_W-1:0]  b_in  [0:ROWS-1],   // tenant B feed, enters where feed_b = 1
  output logic signed [DATA_W-1:0]  a_out [0:ROWS-1],

  input  logic [COLS-1:0]           mul_en_in,
  output logic [COLS-1:0]           mul_en_out,
  output logic signed [PSUM_W-1:0]  psum_out [0:COLS-1]
);

  if (ROWS < 1 || COLS < 1) begin : g_invalid_geometry
    $error("systolic_array: ROWS and COLS must both be positive");
  end

  if (SLICE_COLS < 1 || COLS % SLICE_COLS != 0) begin : g_invalid_slices
    $error("systolic_array: COLS (%0d) must be a multiple of SLICE_COLS (%0d)", COLS, SLICE_COLS);
  end

  // Include the boundary at index zero and the output after the last PE.
  logic signed [DATA_W-1:0] a_link [0:ROWS-1][0:COLS];
  logic signed [DATA_W-1:0] w_link [0:ROWS][0:COLS-1];
  logic signed [PSUM_W-1:0] p_link [0:ROWS][0:COLS-1];
  logic                    m_link [0:ROWS][0:COLS-1];

  generate
    for (genvar j = 0; j < COLS; j++) begin : col_boundary
      assign w_link[0][j] = w_in[j];
      assign w_out[j] = w_link[ROWS][j];
      assign p_link[0][j] = '0;
      assign psum_out[j] = p_link[ROWS][j];
      assign m_link[0][j] = mul_en_in[j];
      // This is the pipelined partition gate, not a result-valid signal.
      assign mul_en_out[j] = m_link[ROWS][j];
    end

    for (genvar i = 0; i < ROWS; i++) begin : row_loop
      assign a_link[i][0] = a_in[i];
      assign a_out[i] = a_link[i][COLS];

      for (genvar j = 0; j < COLS; j++) begin : col_loop
        localparam int S = j / SLICE_COLS;
        logic signed [DATA_W-1:0] a_pe;

        // Only the first column of a slice can switch to the B feed.
        if (j % SLICE_COLS == 0) begin : g_feed_mux
          assign a_pe = feed_b[S] ? b_in[i] : a_link[i][j];
        end else begin : g_feed_left
          assign a_pe = a_link[i][j];
        end

        pe #(
          .DATA_W(DATA_W),
          .PSUM_W(PSUM_W)
        ) pe_inst (
          .clk(clk),
          .rst_n(rst_n),
          .en(en[S]),
          .w_load(w_load[S]),
          .w_swap(w_swap[S]),
          .w_in(w_link[i][j]),
          .w_out(w_link[i+1][j]),
          .a_in(a_pe),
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
