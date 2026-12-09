// mt_core_pkg.sv - M4 gate: two networks on one array, checked against golden bit for bit.
//
// The test plays the firmware for both tenants. One round:
//   1. lay out each tenant's layers in its own buffers (random gaps), load X, W and bias in the
//      native layout (docs/datapath.md), fill each Y region and one guard word on each side with ones;
//   2. set the mode, overlap and slice limits, raise `active` and push all of a tenant's layers into
//      its queue (tenant B can start a random number of cycles later);
//   3. wait until each tenant reports all its layers done, drop `active`;
//   4. read every Y word back.
// While a round runs, `hold` randomly freezes one tenant or the other, so each tenant must keep its
// own timing while the other stalls.
//
// Y check per word q, lane c (n = 12q + c): n < N is the golden value; lanes of a computed output
// group past N (n < 3*ceil(N/3)) are 0; groups past ceil(N/3) are never written, so they keep the
// fill. Both guards must keep the fill. The accumulator must never overflow.
//
// Tests:
//   mt_one_test  one tenant at a time (A, then B), every layer case, slice limits 1..4, overlap off/on
//   mt_two_test  both tenants at once, random layer pairs, all four modes, overlap off/on
//   mt_net_test  LeNet-5 + LeNet-5 in every mode, overlap off/on; prints a cycle table (no holds)
//
// Every test ends with exactly one line:  PASS mt_core.<test> seed=<s> ...  or  FAIL ...

`include "uvm_macros.svh"

package mt_core_pkg;
  timeunit 1ns;
  timeprecision 1ps;

  import uvm_pkg::*;
  import dnn_pkg::*;
  import mt_core_geom_pkg::*;
  import tb_common_pkg::hex_vector_reader;

  typedef logic [ADDR_W-1:0]      addr_t;
  typedef logic [COLS*DATA_W-1:0] y_word_t;

  class layer_job;
    hex_vector_reader vec;
    string name;
    int kt, nt, x_base, w_base, b_base, y_base;
    longint work;
  endclass

  class mt_core_base_test extends uvm_test;
    virtual mt_core_if vif;
    string layer_root = "vectors/layer";
    string net_root   = "vectors/net_lenet5";
    string layer_names[$] = '{"one_tile", "k_lt_rows_n_lt_cols", "extreme_min_min", "extreme_min_max",
                              "saturate", "zeros", "one_by_one", "shift0_relu", "shift31_scale_max",
                              "scale0", "k_not_multiple", "k_gt_rows_n_gt_cols", "n_multi_tile",
                              "tall_m", "fc_like", "random_00", "random_01", "random_02", "random_03",
                              "random_04", "random_05", "random_06", "random_07"};
    string net_names[$] = '{"00_conv1", "01_conv2", "02_fc1", "03_fc2", "04_fc3"};

    int seed, rounds, layers, y_words, both_feeding, overlap_swaps, regrants, hold_cycles;
    int hold_pct = 10;
    bit running;
    int finished;
    int round_cycles, finish_cycle [2];
    int x_ptr [2], w_ptr [2], b_ptr [2], y_ptr [2];
    `uvm_component_utils(mt_core_base_test)

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual mt_core_if)::get(this, "", "vif", vif))
        `uvm_fatal("NOVIF", "mt_core test interface missing")
      void'($value$plusargs("SEED=%d", seed));
    endfunction

    // ---------------------------------------------------------------- jobs
    function string root_of(string root);
      int probe = $fopen({root, "/meta.txt"}, "r");
      if (probe) $fclose(probe);
      return root;
    endfunction

    function hex_vector_reader load_vec(string root, string name);
      hex_vector_reader v = new("vectors");
      int probe = $fopen({root, "/", name, "/meta.txt"}, "r");
      if (probe) $fclose(probe);
      else root = {"../../../", root};
      v.load({root, "/", name});
      if (v.M <= 0 || v.K <= 0 || v.N <= 0 || v.M > ACC_DEPTH || v.x_count != v.M*v.K ||
          v.w_count != v.K*v.N || v.bias_count != v.N || v.y_count != v.M*v.N)
        `uvm_fatal("VEC", $sformatf("%s: bad vector case", name))
      return v;
    endfunction

    function void reset_layout();
      foreach (x_ptr[t]) begin
        x_ptr[t] = $urandom_range(0, 7);
        w_ptr[t] = $urandom_range(0, 7);
        b_ptr[t] = $urandom_range(0, 3);
        y_ptr[t] = 1 + $urandom_range(0, 7);
      end
    endfunction

    // Places a layer in tenant t's buffers. Returns null when it does not fit.
    function layer_job place(int t, string root, string name, int gap);
      layer_job j = new;
      j.vec = load_vec(root, name);
      j.name = name;
      j.kt = (j.vec.K + ROWS - 1) / ROWS;
      j.nt = (j.vec.N + COLS - 1) / COLS;
      j.x_base = x_ptr[t];
      j.w_base = w_ptr[t];
      j.b_base = b_ptr[t];
      j.y_base = y_ptr[t];
      if (j.x_base + j.kt*j.vec.M > MEM_DEPTH || j.w_base + j.nt*j.kt*ROWS > MEM_DEPTH ||
          j.b_base + j.nt + 1 > BIAS_DEPTH || j.y_base + j.vec.M*j.nt + 1 > MEM_DEPTH)
        return null;
      x_ptr[t] += j.kt*j.vec.M + $urandom_range(0, gap);
      w_ptr[t] += j.nt*j.kt*ROWS + $urandom_range(0, gap);
      b_ptr[t] += j.nt + 1 + $urandom_range(0, gap);         // +1: a tile may read the next bias word
      y_ptr[t] += j.vec.M*j.nt + 2 + $urandom_range(0, gap);  // room for the high guard
      return j;
    endfunction

    // work left from each layer to the end of the network: M * KT * output groups
    function void set_work(layer_job jobs[$]);
      longint left = 0;
      for (int i = jobs.size() - 1; i >= 0; i--) begin
        left += longint'(jobs[i].vec.M) * jobs[i].kt * ((jobs[i].vec.N + 2) / 3);
        jobs[i].work = left;
      end
    endfunction

    // ---------------------------------------------------------------- host side
    function logic [ROWS*DATA_W-1:0] x_word(layer_job j, int m, int kt);
      x_word = '0;
      for (int r = 0; r < ROWS; r++)
        if (kt*ROWS+r < j.vec.K) x_word[r*DATA_W +: DATA_W] = j.vec.x[m*j.vec.K + kt*ROWS + r];
    endfunction

    function logic [COLS*DATA_W-1:0] w_word(layer_job j, int nt, int kt, int r);
      int k = kt*ROWS + r;
      w_word = '0;
      for (int c = 0; c < COLS; c++)
        if (k < j.vec.K && nt*COLS+c < j.vec.N) w_word[c*DATA_W +: DATA_W] = j.vec.w[k*j.vec.N + nt*COLS + c];
    endfunction

    function logic [COLS*BIAS_W-1:0] bias_word(layer_job j, int nt);
      bias_word = '0;
      for (int c = 0; c < COLS; c++)
        if (nt*COLS+c < j.vec.N) bias_word[c*BIAS_W +: BIAS_W] = j.vec.bias[nt*COLS + c];
    endfunction

    task preload(int t, layer_job j);
      for (int kt = 0; kt < j.kt; kt++)
        for (int m = 0; m < j.vec.M; m++) begin
          vif.x_wr_en[t] = 1; vif.x_wr_addr[t] = addr_t'(j.x_base + kt*j.vec.M + m);
          vif.x_wr_data[t] = x_word(j, m, kt);
          @(negedge vif.clk);
        end
      vif.x_wr_en[t] = 0;
      for (int nt = 0; nt < j.nt; nt++) begin
        vif.bias_wr_en[t] = 1; vif.bias_wr_addr[t] = addr_t'(j.b_base + nt); vif.bias_wr_data[t] = bias_word(j, nt);
        @(negedge vif.clk);
        vif.bias_wr_en[t] = 0;
        for (int kt = 0; kt < j.kt; kt++)
          for (int r = 0; r < ROWS; r++) begin
            vif.w_wr_en[t] = 1; vif.w_wr_addr[t] = addr_t'(j.w_base + (nt*j.kt + kt)*ROWS + r);
            vif.w_wr_data[t] = w_word(j, nt, kt, r);
            @(negedge vif.clk);
          end
        vif.w_wr_en[t] = 0;
      end
      for (int i = -1; i <= j.vec.M*j.nt; i++) begin
        vif.y_wr_en[t] = 1; vif.y_wr_addr[t] = addr_t'(j.y_base + i); vif.y_wr_data[t] = '1;
        @(negedge vif.clk);
      end
      vif.y_wr_en[t] = 0;
    endtask

    task push(int t, layer_job j);
      while (vif.q_ready[t] !== 1'b1) @(negedge vif.clk);
      vif.q_push[t] = 1;
      vif.q_m[t] = M_W'(j.vec.M);  vif.q_kt[t] = DIM_W'(j.kt);  vif.q_nt[t] = DIM_W'(j.nt);
      vif.q_n[t] = DIM_W'(j.vec.N);
      vif.q_x_base[t] = addr_t'(j.x_base);  vif.q_w_base[t] = addr_t'(j.w_base);
      vif.q_b_base[t] = addr_t'(j.b_base);  vif.q_y_base[t] = addr_t'(j.y_base);
      vif.q_scale[t] = SCALE_W'(j.vec.scale);  vif.q_shift[t] = SHIFT_W'(j.vec.shift);
      vif.q_relu[t] = (j.vec.relu != 0);  vif.q_work[t] = WORK_W'(j.work);
      @(negedge vif.clk);
      vif.q_push[t] = 0;
      // the queue must use what it latched
      vif.q_m[t] = $urandom;  vif.q_kt[t] = $urandom;  vif.q_n[t] = $urandom;
      vif.q_x_base[t] = $urandom;  vif.q_y_base[t] = $urandom;
    endtask

    task read_y(int t, int address, output y_word_t word);
      vif.y_rd_addr[t] = addr_t'(address);
      vif.y_rd_en[t] = 1;
      @(negedge vif.clk);
      if (vif.y_rd_valid[t] !== 1'b1) `uvm_fatal("READ", $sformatf("tenant %0d: no Y read reply at %0d", t, address))
      word = vif.y_rd_data[t];
      vif.y_rd_en[t] = 0;
    endtask

    task check_y(int t, layer_job j, string tag);
      y_word_t word;
      int groups = (j.vec.N + 2) / 3;
      read_y(t, j.y_base - 1, word);
      if (word !== '1) `uvm_error("GUARD", $sformatf("%s tenant %0d %s changed the low Y guard", tag, t, j.name))
      for (int m = 0; m < j.vec.M; m++)
        for (int q = 0; q < j.nt; q++) begin
          read_y(t, j.y_base + m*j.nt + q, word);
          for (int c = 0; c < COLS; c++) begin
            int n = q*COLS + c;
            data_t expected = (n < j.vec.N) ? data_t'(j.vec.y_expected[m*j.vec.N + n]) :
                              (n < 3*groups) ? data_t'(0) : data_t'(8'hFF);
            if (word[c*DATA_W +: DATA_W] !== expected)
              `uvm_error("YDATA", $sformatf("%s tenant %0d %s row=%0d word=%0d lane=%0d got=%h expected=%h",
                                           tag, t, j.name, m, q, c, word[c*DATA_W +: DATA_W], expected))
          end
          y_words++;
        end
      read_y(t, j.y_base + j.vec.M*j.nt, word);
      if (word !== '1) `uvm_error("GUARD", $sformatf("%s tenant %0d %s changed the high Y guard", tag, t, j.name))
    endtask

    // ---------------------------------------------------------------- one round
    task run_round(layer_job jobs [2][$], int mode, bit overlap, int limit [2], int offset_b,
                   bit holds, string tag);
      int done0 [2];
      int timeout = 4000;
      for (int t = 0; t < 2; t++) begin
        set_work(jobs[t]);
        foreach (jobs[t][i]) begin
          preload(t, jobs[t][i]);
          timeout += jobs[t][i].kt * ((jobs[t][i].vec.N + 2) / 3) * (jobs[t][i].vec.M + 80);
        end
        done0[t] = vif.layers_done[t];
      end
      if (holds) timeout *= 3;
      vif.mode = 2'(mode);
      vif.overlap_en = overlap;
      vif.max_slices[0] = 3'(limit[0]);
      vif.max_slices[1] = 3'(limit[1]);
      round_cycles = 0;
      finish_cycle = '{0, 0};
      running = 1;
      fork
        begin : watchdog
          while (running) begin
            @(negedge vif.clk);
            round_cycles++;
            if (round_cycles > timeout) `uvm_fatal("TIMEOUT", $sformatf("%s: round never finished (layers_done=%0d/%0d busy=%b active=%b q_ready=%b count=%0d/%0d)",
                                                                tag, vif.layers_done[0], vif.layers_done[1], vif.busy, vif.active,
                                                                vif.q_ready, vif.count_a, vif.count_b))
          end
        end
        begin : holder
          while (running) begin
            @(negedge vif.clk);
            for (int t = 0; t < 2; t++) begin
              vif.hold[t] = holds && ($urandom_range(0, 99) < hold_pct);
              hold_cycles += vif.hold[t];
            end
          end
          vif.hold = '0;
        end
      join_none
      finished = 0;
      for (int t = 0; t < 2; t++) begin
        automatic int tt = t;
        if (jobs[tt].size() == 0) finished++;
        else fork
          begin
            if (tt == 1) repeat (offset_b) @(negedge vif.clk);
            vif.active[tt] = 1;
            foreach (jobs[tt][i]) push(tt, jobs[tt][i]);
            while (int'(vif.layers_done[tt]) != done0[tt] + jobs[tt].size() || vif.busy[tt] !== 1'b0)
              @(negedge vif.clk);
            finish_cycle[tt] = round_cycles;
            vif.active[tt] = 0;
            finished++;
          end
        join_none
      end
      wait (finished == 2);
      running = 0;
      repeat (2) @(negedge vif.clk);
      if (vif.ovf !== 1'b0) `uvm_error("OVF", $sformatf("%s: accumulator overflow", tag))
      for (int t = 0; t < 2; t++) foreach (jobs[t][i]) begin
        check_y(t, jobs[t][i], tag);
        layers++;
      end
      rounds++;
      `uvm_info("ROUND", $sformatf("%s mode=%0d overlap=%0d limit=%0d/%0d offset=%0d layers=%0d/%0d cycles A=%0d B=%0d",
                                  tag, mode, overlap, limit[0], limit[1], offset_b, jobs[0].size(),
                                  jobs[1].size(), finish_cycle[0], finish_cycle[1]), UVM_LOW)
    endtask

    // ---------------------------------------------------------------- background
    task monitor();
      forever begin
        @(posedge vif.clk);
        if (vif.rst_n !== 1'b1) continue;
        if (vif.feeding === 2'b11) both_feeding++;
        overlap_swaps += vif.swap_overlap[0] + vif.swap_overlap[1];
        regrants += vif.regrant[0] + vif.regrant[1];
      end
    endtask

    virtual task run_rounds();
    endtask

    virtual function bit exercised();
      return 1;
    endfunction

    task run_phase(uvm_phase phase);
      phase.raise_objection(this);
      `uvm_info("SEED", $sformatf("seed=%0d", seed), UVM_NONE)
      fork monitor(); join_none
      repeat (3) @(negedge vif.clk);
      vif.rst_n = 1;
      @(negedge vif.clk);
      run_rounds();
      phase.drop_objection(this);
    endtask

    function void report_phase(uvm_phase phase);
      uvm_report_server server = uvm_report_server::get_server();
      int errors = server.get_severity_count(UVM_ERROR) + server.get_severity_count(UVM_FATAL);
      bit ok = (errors == 0 && rounds > 0 && exercised());
      $display("%s mt_core.%s seed=%0d rounds=%0d layers=%0d Y_words=%0d both_feeding=%0d overlap_swaps=%0d regrants=%0d hold_cycles=%0d errors=%0d",
               ok ? "PASS" : "FAIL", get_type_name(), seed, rounds, layers, y_words, both_feeding,
               overlap_swaps, regrants, hold_cycles, errors);
    endfunction
  endclass

  // One tenant at a time: every layer case on A, then on B, at every slice limit, overlap off and on.
  class mt_one_test extends mt_core_base_test;
    `uvm_component_utils(mt_one_test)
    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    task run_rounds();
      for (int t = 0; t < 2; t++)
        for (int ov = 0; ov < 2; ov++)
          foreach (layer_names[i]) begin
            layer_job jobs [2][$];
            int limit [2] = '{0, 0};
            reset_layout();
            jobs[t].push_back(place(t, layer_root, layer_names[i], 7));
            limit[t] = (i + ov) % 4 + 1;                        // 1..4 slices
            run_round(jobs, 3, ov[0], limit, 0, 1, $sformatf("one[%0d]", t));
          end
    endtask

    function bit exercised();
      if (overlap_swaps == 0) `uvm_error("COVER", "no weight swap overlapped a draining pass")
      if (hold_cycles == 0) `uvm_error("COVER", "hold was never used")
      return overlap_swaps != 0 && hold_cycles != 0;
    endfunction
  endclass

  // Both tenants at once: random layer lists, all modes, overlap off and on, random holds and offsets.
  class mt_two_test extends mt_core_base_test;
    int per_setting = 4;
    `uvm_component_utils(mt_two_test)
    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    task run_rounds();
      for (int mode = 0; mode < 4; mode++)
        for (int ov = 0; ov < 2; ov++)
          for (int r = 0; r < per_setting; r++) begin
            layer_job jobs [2][$];
            int limit [2] = '{0, 0};
            reset_layout();
            for (int t = 0; t < 2; t++) begin
              int n = $urandom_range(1, 3);
              for (int k = 0; k < n; k++) begin
                layer_job j = place(t, layer_root, layer_names[$urandom_range(0, layer_names.size()-1)], 7);
                if (j != null) jobs[t].push_back(j);
              end
            end
            run_round(jobs, mode, ov[0], limit, $urandom_range(0, 400), 1, "two");
          end
    endtask

    function bit exercised();
      if (both_feeding == 0) `uvm_error("COVER", "the two tenants never streamed at the same time")
      if (overlap_swaps == 0) `uvm_error("COVER", "no weight swap overlapped a draining pass")
      if (regrants == 0) `uvm_error("COVER", "no tenant ever changed its slice count")
      return both_feeding != 0 && overlap_swaps != 0 && regrants != 0;
    endfunction
  endclass

  // LeNet-5 + LeNet-5 in every mode, overlap off and on, no holds. Prints the cycle table for M5.
  class mt_net_test extends mt_core_base_test;
    string mix_names[$] = '{"n_multi_tile", "tall_m", "fc_like", "k_gt_rows_n_gt_cols"};
    `uvm_component_utils(mt_net_test)
    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void lenet(int t, ref layer_job jobs [2][$]);
      foreach (net_names[i]) begin
        layer_job j = place(t, net_root, net_names[i], 0);
        if (j == null) `uvm_fatal("FIT", $sformatf("LeNet-5 %s does not fit tenant %0d's buffers", net_names[i], t))
        jobs[t].push_back(j);
      end
    endfunction

    task run_rounds();
      int limit [2] = '{0, 0};
      for (int ov = 0; ov < 2; ov++) begin
        layer_job jobs [2][$];
        reset_layout();
        lenet(0, jobs);
        run_round(jobs, 3, ov[0], limit, 0, 0, "net-alone");
        $display("CYCLES lenet x1 alone overlap=%0d total=%0d", ov, finish_cycle[0]);
      end
      for (int ov = 0; ov < 2; ov++)
        for (int mode = 0; mode < 4; mode++) begin
          layer_job jobs [2][$];
          reset_layout();
          lenet(0, jobs);
          lenet(1, jobs);
          run_round(jobs, mode, ov[0], limit, 0, 0, "net-pair");
          $display("CYCLES lenet x2 mode=%0d overlap=%0d A=%0d B=%0d total=%0d", mode, ov,
                   finish_cycle[0], finish_cycle[1],
                   (finish_cycle[0] > finish_cycle[1]) ? finish_cycle[0] : finish_cycle[1]);
        end
      // Two different networks: LeNet-5 on A, a short wide layer mix on B (work differs, so
      // dynamic mode can pick 3+1 or 1+3 splits).
      for (int mode = 0; mode < 4; mode++) begin
        layer_job jobs [2][$];
        reset_layout();
        lenet(0, jobs);
        foreach (mix_names[i]) begin
          layer_job j = place(1, layer_root, mix_names[i], 0);
          if (j == null) `uvm_fatal("FIT", $sformatf("%s does not fit tenant 1's buffers", mix_names[i]))
          jobs[1].push_back(j);
        end
        run_round(jobs, mode, 1'b1, limit, 0, 0, "net-mix");
        $display("CYCLES lenet+mix mode=%0d overlap=1 A=%0d B=%0d total=%0d", mode,
                 finish_cycle[0], finish_cycle[1],
                 (finish_cycle[0] > finish_cycle[1]) ? finish_cycle[0] : finish_cycle[1]);
      end
    endtask
  endclass
endpackage : mt_core_pkg
