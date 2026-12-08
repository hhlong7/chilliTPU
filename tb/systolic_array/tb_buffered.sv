// Standalone check for wavefront timing, independent feeds, and shadow loading.
module tb_systolic_array_buffered #(
  parameter int ROWS = 3,
  parameter int COLS = 5,
  parameter int BANKS = 2,
  parameter int FIRST_HEAD = COLS / 2,
  parameter int DATA_W = 8,
  parameter int PSUM_W = 32
);
  timeunit 1ns;
  timeprecision 1ps;

  localparam int SAMPLES = 6;
  localparam int STREAM_CYCLES = 2 * (ROWS + COLS + SAMPLES + 4);
  localparam logic [COLS-1:0] FIRST_COMMIT = '1 >> (COLS/2);
  typedef logic signed [DATA_W-1:0] data_t;
  typedef logic signed [PSUM_W-1:0] psum_t;

  logic clk = 0;
  logic rst_n = 0, en = 0;
  data_t w_in [0:COLS-1];
  wire signed [DATA_W-1:0] w_out [0:COLS-1];
  wire signed [DATA_W-1:0] a_in [0:ROWS-1];
  wire signed [DATA_W-1:0] a_out [0:ROWS-1];
  logic [COLS-1:0] mul_en_in = '1;
  wire [COLS-1:0] mul_en_out;
  wire signed [PSUM_W-1:0] psum_out [0:COLS-1];
  logic [COLS-1:0] w_feed_en = '0, w_valid = '0, w_commit = '0;
  wire [COLS-1:0] w_request, w_tile_ready;
  logic [BANKS-1:0] a_feed_en = '0, a_valid = '0;
  logic [BANKS-1:0][$clog2(COLS)-1:0] a_start_col = '0;
  data_t a_feed [0:BANKS-1][0:ROWS-1];
  wire [BANKS-1:0] a_request;

  int accepted_weights[COLS];
  bit [COLS-1:0] last_weight_transfer = '0;

  always #5 clk = ~clk;
  for (genvar r = 0; r < ROWS; r++) assign a_in[r] = '0;

  systolic_array #(
    .ROWS(ROWS), .COLS(COLS), .DATA_W(DATA_W), .ACT_BANKS(BANKS)
  ) dut (.w_load(1'b0), .w_swap(1'b0), .*);

  function automatic int weight(input int tile, r, c);
    if (DATA_W == 32 && tile == 0 && c == COLS-1) return 32'sh80000000;
    return 2 + tile * 3 + r - 2 * c;
  endfunction

  function automatic int activation(input int bank, sample, r);
    if (DATA_W == 32 && sample == 0) return 32'sh80000000;
    return sample < 0 ? 0 : 2 + bank * 11 - sample * 3 + r;
  endfunction

  task automatic drive_weights(input int tile, tick);
    for (int c = 0; c < COLS; c++) begin
      w_valid[c] = ((tick + c) % 3 != 1);
      w_in[c] = data_t'(weight(tile, w_commit[c] && w_tile_ready[c]
                                  ? ROWS-1 : ROWS-1-accepted_weights[c], c));
    end
  endtask

  // Count accepted beats, including the one still buffered before the shift.
  task automatic step;
    logic ready, request;
    psum_t held_sum[COLS];
    data_t held_a[ROWS];
    logic [COLS-1:0] held_gate;
    #1;
    held_gate = mul_en_out;
    for (int r = 0; r < ROWS; r++) held_a[r] = a_out[r];
    for (int c = 0; c < COLS; c++) begin
      held_sum[c] = psum_out[c];
      ready = accepted_weights[c] == ROWS && !last_weight_transfer[c];
      request = w_feed_en[c] && (accepted_weights[c] < ROWS || (ready && w_commit[c]));
      if (w_tile_ready[c] !== ready || w_request[c] !== request)
        $fatal(1, "weight handshake col=%0d got ready/request=%b%b expected=%b%b",
               c, w_tile_ready[c], w_request[c], ready, request);
      if (ready && w_commit[c]) accepted_weights[c] = 0;
      last_weight_transfer[c] = request && w_valid[c];
      if (last_weight_transfer[c]) accepted_weights[c]++;
    end
    @(posedge clk);
    #1;
    if (!en) begin
      if (mul_en_out !== held_gate) $fatal(1, "gate changed during stall");
      for (int r = 0; r < ROWS; r++)
        if (a_out[r] !== held_a[r]) $fatal(1, "activation changed during stall");
      for (int c = 0; c < COLS; c++)
        if (psum_out[c] !== held_sum[c]) $fatal(1, "sum changed during stall");
    end
  endtask

  task automatic stream(input int tile, input bit preload);
    int staged[BANKS], sent[BANKS];
    int injected[BANKS][STREAM_CYCLES];
    int t, head, bank, distance, at_head, sample;
    psum_t expected;
    bit request, result_valid;

    t = 0;
    head = tile == 0 ? FIRST_HEAD : COLS/2+1;
    for (int b = 0; b < BANKS; b++) begin
      staged[b] = -1;
      sent[b] = 0;
    end

    for (int tick = 0; tick < STREAM_CYCLES; tick++) begin
      @(negedge clk);
      // Both banks can fill while stalled. Bank 1 then runs with bubbles
      // while bank 0 can still provide consecutive samples to its columns.
      en = tick % 4 >= 2;
      w_commit = '0;
      if (preload) drive_weights(tile+1, tick);
      a_feed_en = '0;
      a_feed_en[0] = 1'b1;
      a_feed_en[1] = head < COLS;
      a_start_col[1] = $clog2(COLS)'(head);
      mul_en_in = '1;
      if (tile != 0) mul_en_in[head] = 1'b0;
      for (int b = 0; b < BANKS; b++) begin
        a_valid[b] = sent[b] < SAMPLES && (b == 0 || tick % 3 != 1);
        for (int r = 0; r < ROWS; r++) a_feed[b][r] = data_t'(activation(b, sent[b], r));
      end
      #1;
      for (int b = 0; b < BANKS; b++) begin
        request = a_feed_en[b] && (staged[b] < 0 || en);
        if (a_request[b] !== request) $fatal(1, "activation request bank=%0d tick=%0d", b, tick);
        if (en) injected[b][t] = staged[b];
        if (request) begin
          staged[b] = a_valid[b] ? sent[b] : -1;
          if (a_valid[b]) sent[b]++;
        end
      end
      step();

      if (en) begin
        for (int c = 0; c < COLS; c++) begin
          bank = int'(c >= head);
          distance = bank == 0 ? c : c - head;
          at_head = t - distance - (ROWS-1);
          sample = at_head >= 0 ? injected[bank][at_head] : -1;
          result_valid = sample >= 0 && mul_en_in[c];
          expected = 0;
          if (result_valid)
            for (int r = 0; r < ROWS; r++)
              expected += psum_t'(activation(bank, sample, r)) * psum_t'(weight(tile, r, c));
          if (psum_out[c] !== expected || mul_en_out[c] !== result_valid)
            $fatal(1, "tile=%0d advance=%0d col=%0d sample=%0d got=%0d expected=%0d",
                   tile, t, c, sample, psum_out[c], expected);
        end
        bank = int'(head < COLS);
        distance = COLS-1 - (bank == 0 ? 0 : head);
        for (int r = 0; r < ROWS; r++) begin
          at_head = t - distance - r;
          sample = at_head >= 0 ? injected[bank][at_head] : -1;
          if (a_out[r] !== data_t'(activation(bank, sample, r)))
            $fatal(1, "activation forwarding advance=%0d row=%0d", t, r);
        end
        t++;
      end
    end
    for (int b = 0; b < BANKS; b++)
      if (sent[b] != (a_feed_en[b] ? SAMPLES : 0)) $fatal(1, "incorrect sample count for bank %0d", b);
    if (mul_en_out !== '0) $fatal(1, "activation stream did not drain");
  endtask

  initial begin
    @(negedge clk);
    if ({a_request, w_request, w_tile_ready} !== '0) $fatal(1, "requests during reset");
    rst_n = 1;
    for (int c = 0; c < COLS; c++) accepted_weights[c] = 0;
    for (int tick = 0; tick < 2*ROWS+3; tick++) begin
      w_feed_en = '1;
      if (tick < 2) w_feed_en[COLS-1] = 1'b0;
      w_commit = tick == 0 ? '1 : '0; // An early commit cannot activate a partial tile.
      drive_weights(0, tick);
      step();
      @(negedge clk);
    end
    for (int c = 0; c < COLS; c++)
      if (w_out[c] !== data_t'(weight(0, ROWS-1, c))) $fatal(1, "weight order col=%0d", c);

    w_commit = '1;
    drive_weights(1, 0); // Accept the first next-tile beat on the commit edge.
    step();
    stream(0, 1);

    @(negedge clk);
    w_commit = FIRST_COMMIT;
    w_valid = '0;
    step();
    @(negedge clk);
    w_commit = ~FIRST_COMMIT;
    step();
    stream(1, 0);

    $display("PASS systolic_array.buffered seed=1 ROWS=%0d COLS=%0d DATA_W=%0d PSUM_W=%0d",
             ROWS, COLS, DATA_W, PSUM_W);
    $finish;
  end

  initial begin
    #10000;
    $fatal(1, "test timed out");
  end
endmodule : tb_systolic_array_buffered
