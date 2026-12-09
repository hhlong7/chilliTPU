// One command computes one (N tile, K tile) pass over all M rows.
// See docs/datapath.md for native addresses, command sequencing and completion.
module datapath #(
  parameter int ROWS = dnn_pkg::ROWS,
  parameter int COLS = dnn_pkg::COLS,
  parameter int LANES = dnn_pkg::OUT_LANES,
  parameter int MEM_DEPTH = 4096,
  parameter int ACC_DEPTH = 1024,
  parameter int ADDR_W = $clog2(MEM_DEPTH > 1 ? MEM_DEPTH : 2),
  // Bias words are 384 bits wide but a layer only needs NT of them, so the bias
  // buffer is much shallower than the others (512 x 384 bits fills one row of
  // block RAMs; 4096 deep would take eight). Bias addresses use the low bits.
  parameter int BIAS_DEPTH = 512,
  localparam int BIAS_AW = $clog2(BIAS_DEPTH > 1 ? BIAS_DEPTH : 2),
  localparam int DATA_W = dnn_pkg::DATA_W,
  localparam int BIAS_W = dnn_pkg::BIAS_W,
  localparam int M_W = $clog2(ACC_DEPTH+1),
  localparam int N_W = $clog2(COLS+1)
) (
  input logic clk, rst_n,
  input logic x_wr_en, w_wr_en, bias_wr_en, y_wr_en,
  input logic [ADDR_W-1:0] x_wr_addr, w_wr_addr, bias_wr_addr, y_wr_addr,
  input logic [ROWS*DATA_W-1:0] x_wr_data,
  input logic [COLS*DATA_W-1:0] w_wr_data, y_wr_data,
  input logic [COLS*BIAS_W-1:0] bias_wr_data,

  input logic y_rd_en,
  input logic [ADDR_W-1:0] y_rd_addr,
  output logic y_rd_valid,
  output logic [COLS*DATA_W-1:0] y_rd_data,

  input logic cmd_valid,
  output logic cmd_ready, done,
  input logic [ADDR_W-1:0] cmd_x_base, cmd_w_base, cmd_bias_addr, cmd_y_base,
  input logic [ADDR_W-1:0] cmd_y_stride,
  input logic [M_W-1:0] cmd_m,
  input logic [N_W-1:0] cmd_n,
  input logic cmd_first_k, cmd_last_k,
  input logic [dnn_pkg::SCALE_W-1:0] cmd_scale,
  input logic [dnn_pkg::SHIFT_W-1:0] cmd_shift,
  input logic cmd_relu,
  input logic ovf_clr,
  output logic ovf
);
  localparam int LATENCY = 1 + ROWS + COLS;
  localparam int BEATS = (COLS + LANES - 1) / LANES;
  localparam int BEAT_W = $clog2(BEATS > 1 ? BEATS : 2);
  localparam int ROW_ADDR_W = $clog2(ACC_DEPTH > 1 ? ACC_DEPTH : 2);
  localparam int WEIGHT_COUNT_W = $clog2(ROWS+1);
  localparam int STEP_W = $clog2(ACC_DEPTH+LATENCY+1);
  typedef enum logic [2:0] {IDLE, LOAD, SWAP, PRIME, FEED, DRAIN, FINISH} state_t;
  typedef struct packed {
    logic valid, first_k, last_k;
    logic [ROW_ADDR_W-1:0] row;
  } row_tag_t;

  state_t state;
  row_tag_t tags [LATENCY];
  logic [ADDR_W-1:0] x_base, w_base, y_stride, y_store_addr;
  logic [M_W-1:0] m_count, y_rows_written;
  logic [N_W-1:0] n_active;
  logic first_k, last_k, relu;
  logic [dnn_pkg::SCALE_W-1:0] scale;
  logic [dnn_pkg::SHIFT_W-1:0] shift;
  logic [STEP_W-1:0] step_count;
  logic [WEIGHT_COUNT_W-1:0] weights_issued;
  logic [COLS*BIAS_W-1:0] bias_word, bias_read_data;
  logic bias_read_valid;
  logic [ROWS*DATA_W-1:0] x_read_data;
  logic [COLS*DATA_W-1:0] w_read_data;
  logic x_read, w_read, w_read_valid;
  logic unused_x_read_valid, unused_skew_ready, unused_skew_valid;
  logic unused_deskew_ready, unused_deskew_valid;
  logic signed [DATA_W-1:0] unused_w_out [COLS], unused_a_out [ROWS];
  logic [COLS-1:0] unused_mul_en_out;
  logic [ADDR_W-1:0] x_read_addr, w_read_addr;
  logic [COLS-1:0] mul_en;
  logic signed [DATA_W-1:0] x [ROWS], weights [COLS], skewed [ROWS];
  dnn_pkg::psum_t partial [COLS], aligned [COLS];
  logic running, advance, feed_valid, deskew_window;
  logic acc_in_ready, acc_out_valid, acc_out_ready;
  dnn_pkg::acc_t acc_input [COLS], acc_output [COLS];
  logic [ROW_ADDR_W-1:0] acc_out_row;

  logic [BEAT_W-1:0] send_beat, receive_beat;
  logic [LANES-1:0][dnn_pkg::ACC_W-1:0] lane_acc;
  logic [LANES-1:0][BIAS_W-1:0] lane_bias;
  logic [LANES-1:0] lane_keep, result_keep;
  logic [LANES-1:0][DATA_W-1:0] result_data;
  logic requant_ready, result_valid;
  logic [COLS*DATA_W-1:0] packed_row, next_packed_row;
  logic store_row;

  assign cmd_ready = rst_n && state == IDLE;
  assign running = state == FEED || state == DRAIN;
  assign feed_valid = state == FEED;
  assign advance = running && (!tags[LATENCY-1].valid || acc_in_ready);
  assign deskew_window = running && step_count >= STEP_W'(ROWS+1) &&
                         step_count < STEP_W'(m_count) + STEP_W'(ROWS+COLS);

  // Prime the synchronous X read, then fetch the next word only when the
  // current word is consumed. The BRAM holds its output during a stall.
  assign x_read = state == PRIME ||
                  (feed_valid && advance && step_count < STEP_W'(m_count)-1'b1);
  assign x_read_addr = x_base + ((state == PRIME) ? '0 : ADDR_W'(step_count)+1'b1);
  assign w_read = state == LOAD && weights_issued < WEIGHT_COUNT_W'(ROWS);
  assign w_read_addr = w_base + ADDR_W'(ROWS-1) - ADDR_W'(weights_issued);

  bram_sdp #(.DATA_W(ROWS*DATA_W), .DEPTH(MEM_DEPTH), .ADDR_W(ADDR_W)) x_mem (
    .clk, .rst_n, .wr_en(cmd_ready && x_wr_en), .wr_addr(x_wr_addr), .wr_data(x_wr_data),
    .rd_en(x_read), .rd_addr(x_read_addr), .rd_data(x_read_data), .rd_valid(unused_x_read_valid)
  );
  bram_sdp #(.DATA_W(COLS*DATA_W), .DEPTH(MEM_DEPTH), .ADDR_W(ADDR_W)) w_mem (
    .clk, .rst_n, .wr_en(cmd_ready && w_wr_en), .wr_addr(w_wr_addr), .wr_data(w_wr_data),
    .rd_en(w_read), .rd_addr(w_read_addr), .rd_data(w_read_data), .rd_valid(w_read_valid)
  );
  bram_sdp #(.DATA_W(COLS*BIAS_W), .DEPTH(BIAS_DEPTH), .ADDR_W(BIAS_AW)) bias_mem (
    .clk, .rst_n, .wr_en(cmd_ready && bias_wr_en), .wr_addr(bias_wr_addr[BIAS_AW-1:0]),
    .wr_data(bias_wr_data), .rd_en(cmd_valid && cmd_ready && cmd_last_k),
    .rd_addr(cmd_bias_addr[BIAS_AW-1:0]), .rd_data(bias_read_data), .rd_valid(bias_read_valid)
  );
  bram_sdp #(.DATA_W(COLS*DATA_W), .DEPTH(MEM_DEPTH), .ADDR_W(ADDR_W)) y_mem (
    .clk, .rst_n, .wr_en(store_row || (cmd_ready && y_wr_en)),
    .wr_addr(store_row ? y_store_addr : y_wr_addr),
    .wr_data(store_row ? next_packed_row : y_wr_data),
    .rd_en(cmd_ready && y_rd_en), .rd_addr(y_rd_addr), .rd_data(y_rd_data), .rd_valid(y_rd_valid)
  );

  for (genvar r = 0; r < ROWS; r++) begin : g_x
    assign x[r] = x_read_data[r*DATA_W +: DATA_W];
  end
  for (genvar c = 0; c < COLS; c++) begin : g_column
    assign weights[c] = w_read_data[c*DATA_W +: DATA_W];
    assign mul_en[c] = (N_W'(c) < n_active);
    assign acc_input[c] = dnn_pkg::acc_t'(aligned[c]);
  end

  skew_buf #(.ROWS(ROWS), .DATA_W(DATA_W)) skew (
    .clk, .rst_n, .advance, .in_valid(feed_valid), .in_ready(unused_skew_ready), .in_data(x),
    .out_valid(unused_skew_valid), .out_data(skewed)
  );
  logic [COLS-1:0] unused_w_request, unused_w_tile_ready;
  logic [0:0] unused_a_request;
  systolic_array #(.ROWS(ROWS), .COLS(COLS), .DATA_W(DATA_W)) array_core (
    .clk, .rst_n, .en(advance), .w_load(state == LOAD && w_read_valid),
    .w_swap(state == SWAP), .w_in(weights), .w_out(unused_w_out), .a_in(skewed),
    .a_out(unused_a_out), .mul_en_in(mul_en), .mul_en_out(unused_mul_en_out), .psum_out(partial),
    // buffered feeds unused: weights load through w_in/w_load, X through a_in (ACT_BANKS = 0)
    .w_feed_en('0), .w_valid('0), .w_request(unused_w_request), .w_tile_ready(unused_w_tile_ready), .w_commit('0),
    .a_feed_en('0), .a_start_col('0), .a_valid('0), .a_feed('{default: '{default: '0}}), .a_request(unused_a_request)
  );
  deskew_buf #(.COLS(COLS)) deskew (
    .clk, .rst_n, .advance, .in_valid(deskew_window), .in_ready(unused_deskew_ready), .in_data(partial),
    .out_valid(unused_deskew_valid), .out_data(aligned)
  );

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      tags <= '{default:'0};
    end else if (advance) begin
      tags[0] <= '{feed_valid, first_k, last_k, ROW_ADDR_W'(step_count)};
      for (int i = 1; i < LATENCY; i++) tags[i] <= tags[i-1];
    end
  end

  accum_mem #(.COLS(COLS), .DEPTH(ACC_DEPTH)) accumulator (
    .clk, .rst_n, .in_valid(running && tags[LATENCY-1].valid), .in_ready(acc_in_ready),
    .in_addr(tags[LATENCY-1].row), .in_first(tags[LATENCY-1].first_k),
    .in_last(tags[LATENCY-1].last_k), .in_data(acc_input),
    .out_valid(acc_out_valid), .out_ready(acc_out_ready), .out_addr(acc_out_row),
    .out_data(acc_output), .ovf_clr, .ovf
  );

  // The accumulator holds the row while the serializer sends each pair.
  always_comb begin
    lane_acc = '0;
    lane_bias = '0;
    lane_keep = '0;
    for (int lane = 0; lane < LANES; lane++) begin
      int column;
      column = int'(send_beat)*LANES + lane;
      if (column < int'(n_active) && column < COLS) begin
        lane_acc[lane] = acc_output[column];
        lane_bias[lane] = bias_word[column*BIAS_W +: BIAS_W];
        lane_keep[lane] = 1;
      end
    end
  end
  assign acc_out_ready = requant_ready && send_beat == BEAT_W'(BEATS-1);

  out_stage #(.LANES(LANES)) requantize (
    .clk, .rst_n, .scale, .shift, .relu,
    .in_valid(acc_out_valid), .in_ready(requant_ready),
    .in_acc(lane_acc), .in_bias(lane_bias), .in_keep(lane_keep),
    .out_valid(result_valid), .out_ready(1'b1), .out_data(result_data), .out_keep(result_keep)
  );

  // The dedicated Y write port can always accept a completed row while busy.
  // Fixed beat framing preserves row boundaries even for zero-keep beats.
  always_comb begin
    next_packed_row = packed_row;
    for (int column = 0; column < COLS; column++)
      if (int'(receive_beat) == column/LANES)
        next_packed_row[column*DATA_W +: DATA_W] =
          result_keep[column%LANES] ? result_data[column%LANES] : '0;
  end
  assign store_row = rst_n && result_valid && receive_beat == BEAT_W'(BEATS-1);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      send_beat <= '0;
      receive_beat <= '0;
      packed_row <= '0;
    end else begin
      if (acc_out_valid && requant_ready)
        send_beat <= acc_out_ready ? '0 : send_beat + 1'b1;
      if (result_valid) begin
        receive_beat <= store_row ? '0 : receive_beat + 1'b1;
        packed_row <= store_row ? '0 : next_packed_row;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state <= IDLE;
      done <= 0;
      {x_base, w_base, y_stride, y_store_addr} <= '0;
      {m_count, y_rows_written, n_active} <= '0;
      {first_k, last_k, relu, scale, shift} <= '0;
      {step_count, weights_issued, bias_word} <= '0;
    end else begin
      done <= 0;
      if (bias_read_valid) bias_word <= bias_read_data;
      if (advance) step_count <= step_count + 1'b1;
      if (store_row) begin
        y_store_addr <= y_store_addr + y_stride;
        y_rows_written <= y_rows_written + 1'b1;
      end

      case (state)
        IDLE: if (cmd_valid) begin
          state <= LOAD;
          x_base <= cmd_x_base;
          w_base <= cmd_w_base;
          y_store_addr <= cmd_y_base;
          y_stride <= cmd_y_stride;
          m_count <= cmd_m;
          n_active <= cmd_n;
          first_k <= cmd_first_k;
          last_k <= cmd_last_k;
          scale <= cmd_scale;
          shift <= cmd_shift;
          relu <= cmd_relu;
          y_rows_written <= '0;
          step_count <= '0;
          weights_issued <= '0;
        end
        LOAD: begin
          if (w_read) weights_issued <= weights_issued + 1'b1;
          if (weights_issued == WEIGHT_COUNT_W'(ROWS)) state <= SWAP;
        end
        SWAP: state <= PRIME;
        PRIME: state <= FEED;
        FEED: if (advance && step_count == STEP_W'(m_count)-1'b1) state <= DRAIN;
        DRAIN: if (advance && step_count == STEP_W'(m_count)+STEP_W'(LATENCY-1))
          state <= FINISH;
        // A non-last pass commits its final accumulator write on this edge.
        // A last pass waits until the last packed Y row is written.
        FINISH: if (!last_k || y_rows_written == m_count) begin
          state <= IDLE;
          done <= 1;
        end
        default: state <= IDLE;
      endcase
    end
  end
endmodule : datapath
