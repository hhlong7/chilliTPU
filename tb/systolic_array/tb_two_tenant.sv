// Two tenants on one array, each with its own weights, inputs, start time and stalls.
// Add +SEED=<n> to the run command for other random data.
// From the repo root (Bash):
//   $ verilator --binary --timing --assert -Wno-fatal -Wno-lint -Wno-style --top-module tb_two_tenant \
//     -Mdir build/two_tenant rtl/pkg/dnn_pkg.sv rtl/pe.sv rtl/systolic_array.sv \
//     tb/systolic_array/tb_two_tenant.sv && build/two_tenant/Vtb_two_tenant
module tb_two_tenant;
  timeunit 1ns;
  timeprecision 1ps;

  localparam int ROWS = 12, COLS = 12, SLICE_COLS = 3, SLICES = COLS / SLICE_COLS;
  localparam int SAMPLES = 20, TILES = 3, ROUNDS = 20;

  logic clk = 0, rst_n = 0;
  logic [SLICES-1:0] en = '0, w_load = '0, w_swap = '0, feed_b = '0;
  logic signed [7:0]  w_in [0:COLS-1], w_out [0:COLS-1];
  logic signed [7:0]  a_in [0:ROWS-1], b_in [0:ROWS-1], a_out [0:ROWS-1];
  logic [COLS-1:0]    mul_en_in = '0, mul_en_out;
  logic signed [31:0] psum_out [0:COLS-1];

  always #5 clk = ~clk;

  systolic_array #(.ROWS(ROWS), .COLS(COLS), .SLICE_COLS(SLICE_COLS)) dut (.*);

  // Random data per tenant (0 = A, 1 = B). Columns are array columns.
  logic signed [7:0] w [2][TILES][ROWS][COLS];
  logic signed [7:0] x [2][TILES][SAMPLES][ROWS];
  int checks = 0, seed = 1;

  function automatic int expected(int who, tile, sample, col);
    int sum = 0;
    if (sample >= 0 && sample < SAMPLES)
      for (int r = 0; r < ROWS; r++) sum += w[who][tile][r][col] * x[who][tile][sample][r];
    return sum;
  endfunction

  task automatic feed(int who, r, logic signed [7:0] value);
    if (who == 0) a_in[r] = value; else b_in[r] = value;
  endtask

  // Run TILES passes on slices first..first+count-1. Touches only those slices.
  task automatic run_tenant(int who, first, count);
    int c0 = first * SLICE_COLS, width = count * SLICE_COLS;
    logic signed [31:0] held [COLS];
    if (count == 0) return;
    repeat ($urandom_range(0, 30)) @(negedge clk);

    for (int r = ROWS-1; r >= 0; r--) begin          // first weights, bottom row first
      @(negedge clk);
      for (int s = first; s < first+count; s++) w_load[s] = 1;
      for (int c = c0; c < c0+width; c++) w_in[c] = w[who][0][r][c];
    end

    for (int tile = 0; tile < TILES; tile++) begin
      @(negedge clk);
      for (int s = first; s < first+count; s++) begin en[s] = 0; w_load[s] = 0; w_swap[s] = 1; end
      @(negedge clk);
      for (int s = first; s < first+count; s++) w_swap[s] = 0;

      for (int t = 0; t < SAMPLES + ROWS + width - 1; t++) begin
        while ($urandom_range(0, 3) == 0) begin      // stall this tenant only
          for (int s = first; s < first+count; s++) begin en[s] = 0; w_load[s] = 0; end
          for (int r = 0; r < ROWS; r++) feed(who, r, 8'($urandom));
          for (int c = c0; c < c0+width; c++) held[c] = psum_out[c];
          @(posedge clk); #1;
          for (int c = c0; c < c0+width; c++)
            if (psum_out[c] !== held[c]) $fatal(1, "tenant %0d col %0d moved during its stall", who, c);
          @(negedge clk);
        end
        for (int s = first; s < first+count; s++) begin
          en[s] = 1;
          w_load[s] = (tile+1 < TILES) && t < ROWS;  // next weights load while this pass streams
        end
        for (int r = 0; r < ROWS; r++)
          feed(who, r, (t-r >= 0 && t-r < SAMPLES) ? x[who][tile][t-r][r] : 8'($urandom));
        for (int c = c0; c < c0+width; c++) begin
          mul_en_in[c] = (t-(c-c0) >= 0) && (t-(c-c0) < SAMPLES);
          if (tile+1 < TILES && t < ROWS) w_in[c] = w[who][tile+1][ROWS-1-t][c];
        end
        @(posedge clk); #1;
        for (int c = c0; c < c0+width; c++) begin
          checks++;
          if (psum_out[c] !== expected(who, tile, t-(ROWS-1)-(c-c0), c))
            $fatal(1, "tenant %0d tile %0d t=%0d col %0d got %0d expected %0d",
                   who, tile, t, c, psum_out[c], expected(who, tile, t-(ROWS-1)-(c-c0), c));
        end
        @(negedge clk);
      end
      for (int s = first; s < first+count; s++) en[s] = 0;
    end
  endtask

  initial begin
    void'($value$plusargs("SEED=%d", seed));
    void'($urandom(seed));
    for (int r = 0; r < ROWS; r++) begin a_in[r] = '0; b_in[r] = '0; end
    for (int c = 0; c < COLS; c++) w_in[c] = '0;
    repeat (2) @(negedge clk);
    rst_n = 1;
    // split = slices owned by A: 0 is all B, SLICES is all A. No reset in between.
    for (int round = 0; round < ROUNDS; round++)
      for (int split = 0; split <= SLICES; split++) begin
        foreach (w[i, j, k, l]) w[i][j][k][l] = 8'($urandom);
        foreach (x[i, j, k, l]) x[i][j][k][l] = 8'($urandom);
        @(negedge clk);
        feed_b = '0;
        if (split < SLICES) feed_b[split] = 1;
        fork
          run_tenant(0, 0, split);
          run_tenant(1, split, SLICES-split);
        join
      end
    $display("PASS systolic_array.two_tenant seed=%0d rounds=%0d checks=%0d", seed, ROUNDS, checks);
    $finish;
  end

  initial begin
    #100ms;
    $fatal(1, "test timed out");
  end
endmodule : tb_two_tenant
