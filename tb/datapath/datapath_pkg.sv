`include "uvm_macros.svh"

package datapath_pkg;
  timeunit 1ns;
  timeprecision 1ps;

  import uvm_pkg::*;
  import dnn_pkg::*;
  import tb_common_pkg::hex_vector_reader;
  import datapath_geom_pkg::*;

  localparam int ADDR_W = $clog2(MEM_DEPTH);
  localparam int M_W = $clog2(ACC_DEPTH+1), N_W = $clog2(COLS+1);
  localparam int BEATS = (COLS + OUT_LANES - 1)/OUT_LANES;
  // Separate native address spaces. Nonzero bases exercise command offsets.
  localparam int X_BASE = 7, W_BASE = 13, BIAS_BASE = 3, Y_BASE = 11;
  typedef logic [ADDR_W-1:0] addr_t;
  typedef logic [COLS*DATA_W-1:0] y_word_t;

  class datapath_scoreboard extends uvm_component;
    virtual datapath_if vif;
    hex_vector_reader vec;
    string case_name;
    int nt, n_tiles;
    bit last_k, monitoring;
    int acc_rows, y_rows, checked_words, stall_cycles;
    `uvm_component_utils(datapath_scoreboard)

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual datapath_if)::get(this, "", "vif", vif))
        `uvm_fatal("NOVIF", "datapath scoreboard interface missing")
    endfunction

    task run_phase(uvm_phase phase);
      forever begin
        @(posedge vif.clk);
        if (!vif.rst_n || !monitoring) continue;
        if (vif.stalled) stall_cycles++;
        if (vif.acc_retire) check_acc();
        if (vif.y_store) begin
          if (!last_k || y_rows >= vec.M ||
              vif.stored_addr !== addr_t'(Y_BASE + y_rows*n_tiles + nt))
            `uvm_error("YADDR", $sformatf("%s tile=%0d row=%0d write addr=%0d",
                                         case_name, nt, y_rows, vif.stored_addr))
          y_rows++;
        end
      end
    endtask

    function void check_acc();
      if (!last_k || acc_rows >= vec.M || int'(vif.acc_row) != acc_rows) begin
        `uvm_error("ACCTAG", $sformatf("%s tile=%0d unexpected accumulator row=%0d (expected %0d)",
                                      case_name, nt, vif.acc_row, acc_rows))
      end else begin
        for (int c = 0; c < COLS; c++) begin
          int n;
          acc_t expected;
          n = nt*COLS + c;
          expected = n < vec.N ? acc_t'(vec.acc_expected[acc_rows*vec.N+n]) : '0;
          if (vif.acc_data[c] !== expected)
            `uvm_error("ACC", $sformatf("%s row=%0d tile=%0d lane=%0d got=%0d expected=%0d",
                                       case_name, acc_rows, nt, c, vif.acc_data[c], expected))
        end
      end
      acc_rows++;
    endfunction

    function void check_y(int m, int tile, y_word_t actual);
      for (int c = 0; c < COLS; c++) begin
        int n;
        data_t expected;
        n = tile*COLS + c;
        expected = n < vec.N ? data_t'(vec.y_expected[m*vec.N+n]) : '0;
        if (actual[c*DATA_W +: DATA_W] !== expected)
          `uvm_error("YDATA", $sformatf("%s row=%0d tile=%0d lane=%0d got=%h expected=%h",
                                       case_name, m, tile, c, actual[c*DATA_W +: DATA_W], expected))
      end
      checked_words++;
    endfunction
  endclass

  class datapath_vector_test extends uvm_test;
    virtual datapath_if vif;
    datapath_scoreboard scoreboard;
    string vector_root = "vectors/layer";
    string probe_case = "one_tile";       // a case that must exist under vector_root
    int seed, cases, expected_cases = 23;
    `uvm_component_utils(datapath_vector_test)

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual datapath_if)::get(this, "", "vif", vif))
        `uvm_fatal("NOVIF", "datapath test interface missing")
      scoreboard = datapath_scoreboard::type_id::create("scoreboard", this);
      void'($value$plusargs("SEED=%d", seed));
    endfunction

    // Gather tiles from the flat D5 matrices. Never carry a value into the
    // padding of the previous tile just because it is adjacent in the file.
    task preload(hex_vector_reader vec, int kt_count, int nt_count);
      for (int kt = 0; kt < kt_count; kt++) begin
        for (int m = 0; m < vec.M; m++) begin
          @(negedge vif.clk);
          vif.x_wr_en = 1;
          vif.x_wr_addr = addr_t'(X_BASE + kt*vec.M + m);
          vif.x_wr_data = '0;
          for (int r = 0; r < ROWS; r++)
            if (kt*ROWS+r < vec.K)
              vif.x_wr_data[r*DATA_W +: DATA_W] = vec.x[m*vec.K+kt*ROWS+r];
        end
      end
      @(negedge vif.clk);
      vif.x_wr_en = 0;

      for (int nt = 0; nt < nt_count; nt++) begin
        vif.bias_wr_en = 1;
        vif.bias_wr_addr = addr_t'(BIAS_BASE + nt);
        vif.bias_wr_data = '0;
        for (int c = 0; c < COLS; c++)
          if (nt*COLS+c < vec.N)
            vif.bias_wr_data[c*BIAS_W +: BIAS_W] = vec.bias[nt*COLS+c];
        @(negedge vif.clk);
        vif.bias_wr_en = 0;

        for (int kt = 0; kt < kt_count; kt++) begin
          for (int r = 0; r < ROWS; r++) begin
            int k;
            k = kt*ROWS + r;
            vif.w_wr_en = 1;
            vif.w_wr_addr = addr_t'(W_BASE + (nt*kt_count+kt)*ROWS + r);
            vif.w_wr_data = '0;
            for (int c = 0; c < COLS; c++)
              if (k < vec.K && nt*COLS+c < vec.N)
                vif.w_wr_data[c*DATA_W +: DATA_W] = vec.w[k*vec.N+nt*COLS+c];
            @(negedge vif.clk);
          end
        end
        vif.w_wr_en = 0;
      end

      // Preload output words and guard words so missing or stray writes show up.
      for (int i = -1; i <= vec.M*nt_count; i++) begin
        vif.y_wr_en = 1;
        vif.y_wr_addr = addr_t'(Y_BASE+i);
        vif.y_wr_data = '1;
        @(negedge vif.clk);
      end
      vif.y_wr_en = 0;
    endtask

    task run_pass(hex_vector_reader vec, int nt, int kt, int kt_count, int nt_count);
      int active_cols, timeout_cycles;
      @(negedge vif.clk);
      if (vif.cmd_ready !== 1'b1)
        `uvm_fatal("CMD", "command interface busy before next tile pass")
      active_cols = vec.N - nt*COLS;
      if (active_cols > COLS) active_cols = COLS;
      scoreboard.nt = nt;
      scoreboard.last_k = (kt == kt_count-1);
      scoreboard.acc_rows = 0;
      scoreboard.y_rows = 0;
      scoreboard.monitoring = 1;

      vif.cmd_x_base = addr_t'(X_BASE + kt*vec.M);
      vif.cmd_w_base = addr_t'(W_BASE + (nt*kt_count+kt)*ROWS);
      vif.cmd_bias_addr = addr_t'(BIAS_BASE + nt);
      vif.cmd_y_base = addr_t'(Y_BASE + nt);
      vif.cmd_y_stride = addr_t'(nt_count);
      vif.cmd_m = M_W'(vec.M);
      vif.cmd_n = N_W'(active_cols);
      vif.cmd_first_k = (kt == 0);
      vif.cmd_last_k = scoreboard.last_k;
      vif.cmd_scale = SCALE_W'(vec.scale);
      vif.cmd_shift = SHIFT_W'(vec.shift);
      vif.cmd_relu = (vec.relu != 0);
      vif.cmd_valid = 1;
      @(negedge vif.clk);
      vif.cmd_valid = 0;

      timeout_cycles = 100 + vec.M*(BEATS+2);
      while (vif.done !== 1'b1 && timeout_cycles > 0) begin
        @(negedge vif.clk);
        timeout_cycles--;
      end
      scoreboard.monitoring = 0;
      if (vif.done !== 1'b1)
        `uvm_fatal("TIMEOUT", $sformatf("%s nt=%0d kt=%0d never completed", scoreboard.case_name, nt, kt))
      if (scoreboard.acc_rows != (scoreboard.last_k ? vec.M : 0) ||
          scoreboard.y_rows != (scoreboard.last_k ? vec.M : 0))
        `uvm_error("COUNT", $sformatf("%s nt=%0d kt=%0d acc rows=%0d Y writes=%0d",
                                     scoreboard.case_name, nt, kt, scoreboard.acc_rows, scoreboard.y_rows))
      if (vif.ovf !== 1'b0)
        `uvm_error("OVF", $sformatf("%s nt=%0d kt=%0d accumulator overflow", scoreboard.case_name, nt, kt))
    endtask

    task read_y(int address, output y_word_t word);
      vif.y_rd_addr = addr_t'(address);
      vif.y_rd_en = 1;
      @(negedge vif.clk);
      if (vif.y_rd_valid !== 1'b1)
        `uvm_fatal("READ", $sformatf("missing Y read response at native address %0d", address))
      word = vif.y_rd_data;
      vif.y_rd_en = 0;
    endtask

    task run_case(string name);
      hex_vector_reader vec;
      int kt_count, nt_count;
      y_word_t word;
      vec = new("vectors");
      vec.load({vector_root, "/", name});
      kt_count = (vec.K+ROWS-1)/ROWS;
      nt_count = (vec.N+COLS-1)/COLS;
      if (vec.M <= 0 || vec.K <= 0 || vec.N <= 0 || vec.M > ACC_DEPTH ||
          X_BASE+kt_count*vec.M > MEM_DEPTH || W_BASE+nt_count*kt_count*ROWS > MEM_DEPTH ||
          BIAS_BASE+nt_count > MEM_DEPTH || Y_BASE+vec.M*nt_count >= MEM_DEPTH ||
          vec.x_count != vec.M*vec.K || vec.w_count != vec.K*vec.N ||
          vec.bias_count != vec.N || vec.acc_count != vec.M*vec.N || vec.y_count != vec.M*vec.N)
        `uvm_fatal("VEC", $sformatf("%s: invalid dimensions or vector counts", name))

      scoreboard.vec = vec;
      scoreboard.case_name = name;
      scoreboard.n_tiles = nt_count;
      preload(vec, kt_count, nt_count);
      // D3: N tiles outside, K tiles inside. No reset between passes or cases.
      for (int nt = 0; nt < nt_count; nt++)
        for (int kt = 0; kt < kt_count; kt++)
          run_pass(vec, nt, kt, kt_count, nt_count);

      read_y(Y_BASE-1, word);
      if (word !== '1) `uvm_error("GUARD", $sformatf("%s changed the low Y guard", name))
      for (int m = 0; m < vec.M; m++)
        for (int nt = 0; nt < nt_count; nt++) begin
          read_y(Y_BASE + m*nt_count + nt, word);
          scoreboard.check_y(m, nt, word);
        end
      read_y(Y_BASE+vec.M*nt_count, word);
      if (word !== '1) `uvm_error("GUARD", $sformatf("%s changed the high Y guard", name))
      @(negedge vif.clk);
      cases++;
      `uvm_info("CASE", $sformatf("%s M=%0d K=%0d N=%0d KT=%0d NT=%0d", name,
                                 vec.M, vec.K, vec.N, kt_count, nt_count), UVM_LOW)
    endtask

    task run_phase(uvm_phase phase);
      int probe;
      phase.raise_objection(this);
      if (!$value$plusargs("DATAPATH_VECTOR_ROOT=%s", vector_root)) begin
        probe = $fopen({vector_root, "/", probe_case, "/meta.txt"}, "r");
        if (probe) $fclose(probe);
        else vector_root = {"../../../", vector_root};
      end
      repeat (2) @(negedge vif.clk);
      vif.rst_n = 1;
      run_cases();
      if (scoreboard.stall_cycles == 0) `uvm_error("STALL", "backpressure was never exercised")
      phase.drop_objection(this);
    endtask

    virtual task run_cases();
      run_case("one_tile");
      run_case("k_lt_rows_n_lt_cols");
      run_case("extreme_min_min");
      run_case("extreme_min_max");
      run_case("saturate");
      run_case("zeros");
      run_case("one_by_one");
      run_case("shift0_relu");
      run_case("shift31_scale_max");
      run_case("scale0");
      run_case("k_not_multiple");
      run_case("k_gt_rows_n_gt_cols");
      run_case("n_multi_tile");
      run_case("tall_m");
      run_case("fc_like");
      for (int i = 0; i < 8; i++) run_case($sformatf("random_%02d", i));
    endtask

    function void report_phase(uvm_phase phase);
      uvm_report_server server;
      int errors;
      server = uvm_report_server::get_server();
      errors = server.get_severity_count(UVM_ERROR) + server.get_severity_count(UVM_FATAL);
      $display("%s datapath.%s seed=%0d cases=%0d Y_words=%0d stalls=%0d errors=%0d",
               errors == 0 && cases == expected_cases ? "PASS" : "FAIL", get_type_name(), seed,
               cases, scoreboard.checked_words, scoreboard.stall_cycles, errors);
    endfunction
  endclass

  // The real quantized LeNet-5 layers (vectors/net_lenet5, batch 1, from sw/fixtures/lenet5
  // via `make vectors`). Each layer's X is the golden output of the previous layer after
  // pooling, so this checks every layer of the network bit for bit, one layer at a time.
  class datapath_net_test extends datapath_vector_test;
    `uvm_component_utils(datapath_net_test)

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
endpackage : datapath_pkg
