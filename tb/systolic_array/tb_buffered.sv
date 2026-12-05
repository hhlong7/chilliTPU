// Standalone check for independent partition feeds, shadow loading, and stalls.
module tb_systolic_array_buffered;
  timeunit 1ns;
  timeprecision 1ps;

  localparam int ROWS = 3;
  localparam int COLS = 5;
  localparam int BANKS = 2;
  localparam int SAMPLES = 6;
  localparam int STREAM_CYCLES = 28;

  logic clk = 0;
  logic rst_n = 0, en = 0;
  logic signed [7:0] w_in [0:COLS-1];
  wire signed [7:0] w_out [0:COLS-1];
  wire signed [7:0] a_in [0:ROWS-1];
  wire signed [7:0] a_out [0:ROWS-1];
  logic [COLS-1:0] mul_en_in = '1;
  wire [COLS-1:0] mul_en_out;
  wire signed [31:0] psum_out [0:COLS-1];
  logic [COLS-1:0] w_feed_en = '0, w_valid = '0, w_commit = '0;
  wire [COLS-1:0] w_request, w_tile_ready;
  logic [BANKS-1:0] a_feed_en = '0, a_valid = '0;
  logic [BANKS-1:0][$clog2(COLS)-1:0] a_start_col = '0;
  logic signed [7:0] a_feed [0:BANKS-1][0:ROWS-1];
  wire [BANKS-1:0] a_request;

  int accepted_weights[COLS];
  bit [COLS-1:0] last_weight_transfer = '0;

  always #5 clk = ~clk;
  for (genvar r = 0; r < ROWS; r++) assign a_in[r] = '0;

  systolic_array #(
    .ROWS(ROWS), .COLS(COLS), .DATA_W(8), .PSUM_W(32), .ACT_BANKS(BANKS)
  ) dut (.w_load(1'b0), .w_swap(1'b0), .*);

  function automatic int weight(input int tile, r, c);
    return 2 + tile * 3 + r - 2 * c;
  endfunction

  function automatic int activation(input int bank, sample, r);
    return sample < 0 ? 0 : 2 + bank * 11 - sample * 3 + r;
  endfunction

  task automatic drive_weights(input int tile, tick);
    for (int c = 0; c < COLS; c++) begin
      w_valid[c] = ((tick + c) % 3 != 1);
      w_in[c] = 8'(weight(tile, w_commit[c] && w_tile_ready[c]
                             ? ROWS-1 : ROWS-1-accepted_weights[c], c));
    end
  endtask

  // Count accepted beats, including the one still buffered before the shift.
  task automatic step;
    logic ready, request;
    logic signed [31:0] held_sum[COLS];
    logic signed [7:0] held_a[ROWS];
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
    int t, head, bank, distance, at_head, sample, expected;
    bit request, result_valid;

    t = 0;
    head = tile == 0 ? 2 : 3;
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
      a_feed_en = '1;
      a_start_col[1] = $clog2(COLS)'(head);
      mul_en_in = tile == 0 ? '1 : 5'b10111;
      for (int b = 0; b < BANKS; b++) begin
        a_valid[b] = sent[b] < SAMPLES && (b == 0 || tick % 3 != 1);
        for (int r = 0; r < ROWS; r++) a_feed[b][r] = 8'(activation(b, sent[b], r));
      end
      #1;
      for (int b = 0; b < BANKS; b++) begin
        request = staged[b] < 0 || en;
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
            for (int r = 0; r < ROWS; r++) expected += activation(bank, sample, r) * weight(tile, r, c);
          if (psum_out[c] !== expected || mul_en_out[c] !== result_valid)
            $fatal(1, "tile=%0d advance=%0d col=%0d sample=%0d got=%0d expected=%0d",
                   tile, t, c, sample, psum_out[c], expected);
        end
        for (int r = 0; r < ROWS; r++) begin
          at_head = t - (COLS-1-head) - r;
          sample = at_head >= 0 ? injected[1][at_head] : -1;
          if (a_out[r] !== 8'(activation(1, sample, r)))
            $fatal(1, "activation forwarding advance=%0d row=%0d", t, r);
        end
        t++;
      end
    end
    for (int b = 0; b < BANKS; b++)
      if (sent[b] != SAMPLES) $fatal(1, "bank %0d did not send all samples", b);
    if (mul_en_out !== '0) $fatal(1, "activation stream did not drain");
  endtask

  initial begin
    @(negedge clk);
    if ({a_request, w_request, w_tile_ready} !== '0) $fatal(1, "requests during reset");
    rst_n = 1;
    for (int c = 0; c < COLS; c++) accepted_weights[c] = 0;
    for (int tick = 0; tick < 9; tick++) begin
      w_feed_en = tick < 2 ? 5'b01111 : '1;
      w_commit = tick == 0 ? '1 : '0; // An early commit cannot activate a partial tile.
      drive_weights(0, tick);
      step();
      @(negedge clk);
    end
    for (int c = 0; c < COLS; c++)
      if (w_out[c] !== 8'(weight(0, ROWS-1, c))) $fatal(1, "weight order col=%0d", c);

    w_commit = '1;
    drive_weights(1, 0); // Accept the first next-tile beat on the commit edge.
    step();
    stream(0, 1);

    @(negedge clk);
    w_commit = 5'b00111;
    w_valid = '0;
    step();
    @(negedge clk);
    w_commit = 5'b11000;
    step();
    stream(1, 0);

    $display("PASS systolic_array.buffered seed=1");
    $finish;
  end

  initial begin
    #10000;
    $fatal(1, "test timed out");
  end
endmodule : tb_systolic_array_buffered
