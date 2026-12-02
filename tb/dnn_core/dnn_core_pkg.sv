// dnn_core_pkg.sv - M2 gate: whole layers through tile_ctrl + datapath, checked against golden.
//
// For each vector case the test plays the host: it picks random buffer bases, loads X, W and
// bias in the native layout (docs/datapath.md), fills the Y region and one guard word on each
// side with all ones, writes the layer config, pulses start, waits for done, and reads every
// Y word back. Unlike the datapath env, nothing here issues commands: tile_ctrl does.
//
// While the layer runs, a noise process writes random data into the case's own X, W, bias and
// Y regions, issues Y reads and pulses start. dnn_core must ignore all of it (host access only
// while busy = 0, start only in IDLE), so any leak shows up as a wrong Y word or a read reply.
//
// Checks per layer: every Y word bit for bit, both guards untouched, no overflow, exactly
// KT x NT command hand-offs, and the cycles output equal to the busy cycles counted here.
//
// Every test ends with exactly one line:  PASS dnn_core.<test> seed=<s> ...  or  FAIL ...

`include "uvm_macros.svh"

package dnn_core_pkg;
  timeunit 1ns;
  timeprecision 1ps;

  import uvm_pkg::*;
  import dnn_pkg::*;
  import dnn_core_geom_pkg::*;
  import tb_common_pkg::hex_vector_reader;

  localparam int BEATS = (COLS + OUT_LANES - 1) / OUT_LANES;
  typedef logic [ADDR_W-1:0]      addr_t;
  typedef logic [COLS*DATA_W-1:0] y_word_t;

  class dnn_core_layer_test extends uvm_test;
    virtual dnn_core_if vif;
    string vector_root = "vectors/layer";
    string probe_case  = "one_tile";     // a case that must exist under vector_root
    int    expected_cases = 23;
    int    pct_noise = 25;               // chance per busy cycle of each kind of stray host access

    int seed, cases, y_words, handoffs, stall_cycles, busy_cycles, noise_writes, noise_reads, noise_starts;
    longint unsigned total_cycles;

    // current case
    hex_vector_reader vec;
    string case_name;
    int kt_count, nt_count, x_base, w_base, b_base, y_base;
    bit noise_on;
    `uvm_component_utils(dnn_core_layer_test)

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual dnn_core_if)::get(this, "", "vif", vif))
        `uvm_fatal("NOVIF", "dnn_core test interface missing")
      void'($value$plusargs("SEED=%d", seed));
    endfunction

    // ---------------------------------------------------------------- host side
    // Random bases that keep every region inside its buffer (Y keeps room for both guards).
    function void pick_bases();
      x_base = $urandom_range(0, MEM_DEPTH - kt_count*vec.M);
      w_base = $urandom_range(0, MEM_DEPTH - nt_count*kt_count*ROWS);
      b_base = $urandom_range(0, BIAS_DEPTH - nt_count);
      y_base = $urandom_range(1, MEM_DEPTH - vec.M*nt_count - 1);
    endfunction

    // Native words gathered from the flat D5 matrices; padding lanes are zero.
    function logic [ROWS*DATA_W-1:0] x_word(int m, int kt);
      x_word = '0;
      for (int r = 0; r < ROWS; r++)
        if (kt*ROWS+r < vec.K) x_word[r*DATA_W +: DATA_W] = vec.x[m*vec.K + kt*ROWS + r];
    endfunction

    function logic [COLS*DATA_W-1:0] w_word(int nt, int kt, int r);
      int k = kt*ROWS + r;
      w_word = '0;
      for (int c = 0; c < COLS; c++)
        if (k < vec.K && nt*COLS+c < vec.N) w_word[c*DATA_W +: DATA_W] = vec.w[k*vec.N + nt*COLS + c];
    endfunction

    function logic [COLS*BIAS_W-1:0] bias_word(int nt);
      bias_word = '0;
      for (int c = 0; c < COLS; c++)
        if (nt*COLS+c < vec.N) bias_word[c*BIAS_W +: BIAS_W] = vec.bias[nt*COLS + c];
    endfunction

    task preload();
      for (int kt = 0; kt < kt_count; kt++)
        for (int m = 0; m < vec.M; m++) begin
          vif.x_wr_en = 1; vif.x_wr_addr = addr_t'(x_base + kt*vec.M + m); vif.x_wr_data = x_word(m, kt);
          @(negedge vif.clk);
        end
      vif.x_wr_en = 0;
      for (int nt = 0; nt < nt_count; nt++) begin
        vif.bias_wr_en = 1; vif.bias_wr_addr = addr_t'(b_base + nt); vif.bias_wr_data = bias_word(nt);
        @(negedge vif.clk);
        vif.bias_wr_en = 0;
        for (int kt = 0; kt < kt_count; kt++)
          for (int r = 0; r < ROWS; r++) begin
            vif.w_wr_en = 1; vif.w_wr_addr = addr_t'(w_base + (nt*kt_count + kt)*ROWS + r);
            vif.w_wr_data = w_word(nt, kt, r);
            @(negedge vif.clk);
          end
        vif.w_wr_en = 0;
      end
      // Y region plus one guard word each side, all ones, so a missing or stray write shows up.
      for (int i = -1; i <= vec.M*nt_count; i++) begin
        vif.y_wr_en = 1; vif.y_wr_addr = addr_t'(y_base + i); vif.y_wr_data = '1;
        @(negedge vif.clk);
      end
      vif.y_wr_en = 0;
    endtask

    task read_y(int address, output y_word_t word);
      vif.y_rd_addr = addr_t'(address);
      vif.y_rd_en = 1;
      @(negedge vif.clk);
      if (vif.y_rd_valid !== 1'b1) `uvm_fatal("READ", $sformatf("no Y read reply at address %0d", address))
      word = vif.y_rd_data;
      vif.y_rd_en = 0;
    endtask

    // ---------------------------------------------------------------- run one layer
    task run_layer();
      int timeout = 1000 + nt_count*kt_count*(vec.M*(BEATS+2) + 200);
      int handoffs0 = handoffs, busy0 = busy_cycles;
      @(negedge vif.clk);
      vif.start = 1;
      vif.cfg_m = M_W'(vec.M);  vif.cfg_kt = DIM_W'(kt_count);  vif.cfg_nt = DIM_W'(nt_count);
      vif.cfg_n = DIM_W'(vec.N);
      vif.cfg_x_base = addr_t'(x_base);  vif.cfg_w_base = addr_t'(w_base);
      vif.cfg_b_base = addr_t'(b_base);  vif.cfg_y_base = addr_t'(y_base);
      vif.cfg_scale = SCALE_W'(vec.scale);  vif.cfg_shift = SHIFT_W'(vec.shift);  vif.cfg_relu = (vec.relu != 0);
      @(negedge vif.clk);
      vif.start = 0;
      // the core must use what it latched
      vif.cfg_m = $urandom;  vif.cfg_kt = $urandom;  vif.cfg_nt = $urandom;  vif.cfg_n = $urandom;
      vif.cfg_x_base = $urandom;  vif.cfg_w_base = $urandom;  vif.cfg_b_base = $urandom;  vif.cfg_y_base = $urandom;
      vif.cfg_scale = $urandom;  vif.cfg_shift = $urandom;  vif.cfg_relu = $urandom;
      if (vif.busy !== 1'b1) `uvm_fatal("START", $sformatf("%s: start not accepted", case_name))
      noise_on = 1;
      while (!(vif.done === 1'b1 && vif.busy === 1'b0)) begin
        @(negedge vif.clk);
        if (--timeout == 0) `uvm_fatal("TIMEOUT", $sformatf("%s: layer never finished", case_name))
      end
      noise_on = 0;
      @(negedge vif.clk);                 // let the noise process release the host ports
      if (vif.ovf !== 1'b0) `uvm_error("OVF", $sformatf("%s: accumulator overflow", case_name))
      if (handoffs - handoffs0 != kt_count*nt_count)
        `uvm_error("CMDS", $sformatf("%s: %0d commands, expected KT x NT = %0d", case_name,
                                     handoffs - handoffs0, kt_count*nt_count))
      if (vif.cycles !== 32'(busy_cycles - busy0))
        `uvm_error("CYCLES", $sformatf("%s: cycles=%0d, counted %0d busy cycles", case_name,
                                       vif.cycles, busy_cycles - busy0))
      total_cycles += vif.cycles;
    endtask

    task check_y();
      y_word_t word;
      read_y(y_base - 1, word);
      if (word !== '1) `uvm_error("GUARD", $sformatf("%s changed the low Y guard", case_name))
      for (int m = 0; m < vec.M; m++)
        for (int nt = 0; nt < nt_count; nt++) begin
          read_y(y_base + m*nt_count + nt, word);
          for (int c = 0; c < COLS; c++) begin
            int n = nt*COLS + c;
            data_t expected = (n < vec.N) ? data_t'(vec.y_expected[m*vec.N + n]) : '0;
            if (word[c*DATA_W +: DATA_W] !== expected)
              `uvm_error("YDATA", $sformatf("%s row=%0d tile=%0d lane=%0d got=%h expected=%h",
                                           case_name, m, nt, c, word[c*DATA_W +: DATA_W], expected))
          end
          y_words++;
        end
      read_y(y_base + vec.M*nt_count, word);
      if (word !== '1) `uvm_error("GUARD", $sformatf("%s changed the high Y guard", case_name))
    endtask

    task run_case(string name);
      vec = new("vectors");
      vec.load({vector_root, "/", name});
      case_name = name;
      kt_count = (vec.K + ROWS - 1) / ROWS;
      nt_count = (vec.N + COLS - 1) / COLS;
      if (vec.M <= 0 || vec.K <= 0 || vec.N <= 0 || vec.M > ACC_DEPTH ||
          kt_count*vec.M > MEM_DEPTH || nt_count*kt_count*ROWS > MEM_DEPTH ||
          nt_count > BIAS_DEPTH || vec.M*nt_count + 2 > MEM_DEPTH ||
          vec.x_count != vec.M*vec.K || vec.w_count != vec.K*vec.N || vec.bias_count != vec.N ||
          vec.y_count != vec.M*vec.N)
        `uvm_fatal("VEC", $sformatf("%s: dimensions do not fit the core or vector counts are wrong", name))
      pick_bases();
      preload();
      run_layer();
      check_y();
      cases++;
      `uvm_info("CASE", $sformatf("%s M=%0d K=%0d N=%0d KT=%0d NT=%0d cycles=%0d (x=%0d w=%0d b=%0d y=%0d)",
                                 name, vec.M, vec.K, vec.N, kt_count, nt_count, vif.cycles,
                                 x_base, w_base, b_base, y_base), UVM_LOW)
    endtask

    virtual task run_cases();
      string names[] = '{"one_tile", "k_lt_rows_n_lt_cols", "extreme_min_min", "extreme_min_max",
                         "saturate", "zeros", "one_by_one", "shift0_relu", "shift31_scale_max",
                         "scale0", "k_not_multiple", "k_gt_rows_n_gt_cols", "n_multi_tile",
                         "tall_m", "fc_like"};
      foreach (names[i]) run_case(names[i]);
      for (int i = 0; i < 8; i++) run_case($sformatf("random_%02d", i));
    endtask

    // ---------------------------------------------------------------- background processes
    // Counts busy cycles, command hand-offs and stalls on every rising edge.
    task monitor();
      forever begin
        @(posedge vif.clk);
        if (vif.rst_n !== 1'b1) continue;
        if (vif.busy === 1'b1) busy_cycles++;
        if (vif.cmd_handoff === 1'b1) handoffs++;
        if (vif.stalled === 1'b1) stall_cycles++;
      end
    endtask

    // Stray host traffic while busy; every bit of it must be ignored.
    task noise();
      bit driving, read_prev;
      forever begin
        @(negedge vif.clk);
        if (read_prev && vif.y_rd_valid === 1'b1)
          `uvm_error("LEAK", $sformatf("%s: host Y read answered while busy", case_name))
        read_prev = 0;
        if (noise_on && vif.busy === 1'b1) begin
          driving = 1;
          vif.x_wr_en = ($urandom_range(0, 99) < pct_noise);
          vif.x_wr_addr = addr_t'(x_base + $urandom_range(0, kt_count*vec.M - 1));
          vif.x_wr_data = {$urandom, $urandom, $urandom};
          vif.w_wr_en = ($urandom_range(0, 99) < pct_noise);
          vif.w_wr_addr = addr_t'(w_base + $urandom_range(0, nt_count*kt_count*ROWS - 1));
          vif.w_wr_data = {$urandom, $urandom, $urandom};
          vif.bias_wr_en = ($urandom_range(0, 99) < pct_noise);
          vif.bias_wr_addr = addr_t'(b_base + $urandom_range(0, nt_count - 1));
          for (int i = 0; i < COLS; i++) vif.bias_wr_data[i*BIAS_W +: BIAS_W] = $urandom;
          vif.y_wr_en = ($urandom_range(0, 99) < pct_noise);
          vif.y_wr_addr = addr_t'(y_base - 1 + $urandom_range(0, vec.M*nt_count + 1));
          vif.y_wr_data = {$urandom, $urandom, $urandom};
          vif.y_rd_en = ($urandom_range(0, 99) < pct_noise);
          vif.y_rd_addr = addr_t'(y_base + $urandom_range(0, vec.M*nt_count - 1));
          vif.start = ($urandom_range(0, 99) < pct_noise);
          noise_writes += vif.x_wr_en + vif.w_wr_en + vif.bias_wr_en + vif.y_wr_en;
          noise_reads += vif.y_rd_en;
          noise_starts += vif.start;
          read_prev = vif.y_rd_en;
        end else if (driving) begin
          driving = 0;
          {vif.x_wr_en, vif.w_wr_en, vif.bias_wr_en, vif.y_wr_en, vif.y_rd_en, vif.start} = '0;
        end
      end
    endtask

    // ---------------------------------------------------------------- phases
    task run_phase(uvm_phase phase);
      int probe;
      phase.raise_objection(this);
      `uvm_info("SEED", $sformatf("seed=%0d", seed), UVM_NONE)
      if (!$value$plusargs("DNN_CORE_VECTOR_ROOT=%s", vector_root)) begin
        probe = $fopen({vector_root, "/", probe_case, "/meta.txt"}, "r");
        if (probe) $fclose(probe);
        else vector_root = {"../../../", vector_root};
      end
      fork monitor(); noise(); join_none
      repeat (3) @(negedge vif.clk);
      vif.rst_n = 1;
      @(negedge vif.clk);
      run_cases();
      if (stall_cycles == 0) `uvm_error("STALL", "accumulator backpressure was never exercised")
      if (noise_writes == 0 || noise_starts == 0) `uvm_error("NOISE", "no stray host traffic was sent")
      phase.drop_objection(this);
    endtask

    function void report_phase(uvm_phase phase);
      uvm_report_server server = uvm_report_server::get_server();
      int errors = server.get_severity_count(UVM_ERROR) + server.get_severity_count(UVM_FATAL);
      $display("%s dnn_core.%s seed=%0d cases=%0d Y_words=%0d cmds=%0d cycles=%0d stalls=%0d stray_writes=%0d stray_reads=%0d stray_starts=%0d errors=%0d",
               (errors == 0 && cases == expected_cases) ? "PASS" : "FAIL", get_type_name(), seed,
               cases, y_words, handoffs, total_cycles, stall_cycles, noise_writes, noise_reads,
               noise_starts, errors);
    endfunction
  endclass

  // The real quantized LeNet-5 layers (vectors/net_lenet5, batch 1, from sw/fixtures/lenet5).
  class dnn_core_net_test extends dnn_core_layer_test;
    `uvm_component_utils(dnn_core_net_test)

    function new(string name, uvm_component parent);
      super.new(name, parent);
      vector_root = "vectors/net_lenet5";
      probe_case = "00_conv1";
      expected_cases = 5;
    endfunction

    task run_cases();
      run_case("00_conv1");
      run_case("01_conv2");
      run_case("02_fc1");
      run_case("03_fc2");
      run_case("04_fc3");
    endtask
  endclass
endpackage : dnn_core_pkg
