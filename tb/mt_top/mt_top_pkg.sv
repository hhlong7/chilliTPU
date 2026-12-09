// mt_top_pkg.sv - board-path test: the whole M4 top driven only through AXI-Lite, with the same
// register sequence the firmware uses (docs/regmap.md, "Running two networks").
//
// One test class per bitstream variant (tb_top clocks only that variant's mt_top):
//   mt_top_m2_test     VARIANT 0: dnn_core, A's list then B's; B's layers reuse A's X, W and bias
//   mt_top_paper_test  VARIANT 1: mode 1, no overlap (MODE writes must be ignored)
//   mt_top_ours_test   VARIANT 2: modes 0, 2, 3 with overlap on and off
//
// Every run: LeNet-5 on tenant A, LeNet-5 on tenant B (or A alone), Y checked bit for bit
// (lanes n < N) and the guard words around each Y region must keep their fill. Then:
//   - the same lists are started again with a slow, random bus and slow polling, and a second
//     START written while the run is busy: CYCLES and Y must not change (the control register
//     makes CYCLES independent of bus timing);
//   - A alone: B's Y region must keep its fill.
// Prints "CYCLES ..." lines for results/m4.md and ends with exactly one PASS/FAIL line.

`include "uvm_macros.svh"

package mt_top_pkg;
  timeunit 1ns;
  timeprecision 1ps;

  import uvm_pkg::*;
  import dnn_pkg::*;
  import dnn_regs_pkg::*;
  import tb_common_pkg::hex_vector_reader;

  localparam int MEM_DEPTH = 4096, BIAS_DEPTH = 512;
  typedef logic [11:0] addr_t;

  class layer_job;
    hex_vector_reader vec;
    string name;
    int kt, nt, x_base, w_base, b_base, y_base;
    longint work;
  endclass

  class mt_top_base_test extends uvm_test;
    virtual axil_if bus;
    int variant = 2;
    int seed, runs, y_words, errors_at_start;
    string net_names[$] = '{"00_conv1", "01_conv2", "02_fc1", "03_fc2", "04_fc3"};
    int x_ptr, w_ptr, b_ptr, y_ptr;
    bit loaded;
    `uvm_component_utils(mt_top_base_test)

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual axil_if)::get(this, "", "bus", bus))
        `uvm_fatal("NOVIF", "no AXI-Lite bus for this variant")
      void'($value$plusargs("SEED=%d", seed));
    endfunction

    // ---------------------------------------------------------------- bus helpers
    task wr(addr_t a, logic [31:0] d);
      bus.write(a, d);
    endtask

    task rd(addr_t a, output logic [31:0] d);
      bus.read(a, d);
    endtask

    function addr_t tb(int t);   // tenant block base
      return t == 0 ? T0_BASE : T1_BASE;
    endfunction

    // ---------------------------------------------------------------- jobs and layout
    function hex_vector_reader load_vec(string name);
      hex_vector_reader v = new("vectors");
      string root = "vectors/net_lenet5";
      int probe = $fopen({root, "/", name, "/meta.txt"}, "r");
      if (probe) $fclose(probe);
      else root = {"../../../", root};
      v.load({root, "/", name});
      if (v.M <= 0 || v.y_count != v.M*v.N) `uvm_fatal("VEC", $sformatf("%s: bad vector case", name))
      return v;
    endfunction

    // Places tenant t's copy of LeNet-5. share = reuse the X/W/bias of `from` (M2's tenant B).
    function void lenet(ref layer_job jobs[$], input layer_job from[$] = '{});
      longint left = 0;
      foreach (net_names[i]) begin
        layer_job j = new;
        j.vec  = load_vec(net_names[i]);
        j.name = net_names[i];
        j.kt   = (j.vec.K + ROWS - 1) / ROWS;
        j.nt   = (j.vec.N + COLS - 1) / COLS;
        if (from.size() != 0) begin
          j.x_base = from[i].x_base; j.w_base = from[i].w_base; j.b_base = from[i].b_base;
        end else begin
          j.x_base = x_ptr; j.w_base = w_ptr; j.b_base = b_ptr;
          x_ptr += j.kt*j.vec.M; w_ptr += j.nt*j.kt*ROWS; b_ptr += j.nt + 1;
        end
        j.y_base = y_ptr;
        y_ptr += j.vec.M*j.nt + 2;
        if (x_ptr > MEM_DEPTH || w_ptr > MEM_DEPTH || b_ptr > BIAS_DEPTH || y_ptr > MEM_DEPTH)
          `uvm_fatal("FIT", "LeNet-5 does not fit the buffers")
        jobs.push_back(j);
      end
      for (int i = jobs.size() - 1; i >= 0; i--) begin
        left += longint'(jobs[i].vec.M) * jobs[i].kt * ((jobs[i].vec.N + 2) / 3);
        jobs[i].work = left;
      end
    endfunction

    // ---------------------------------------------------------------- buffer window
    task store(int t, int cmd_lsb, int address, logic [383:0] data, int words32);
      for (int i = 0; i < words32; i++) wr(BUF_DATA0_ADDR + addr_t'(4*i), data[32*i +: 32]);
      wr(BUF_ADDR_ADDR, 32'(address));
      wr(BUF_CMD_ADDR, (32'(1) << cmd_lsb) | (32'(t) << BUF_CMD_TENANT_LSB));
    endtask

    task fetch(int t, int address, output logic [95:0] word);
      logic [31:0] d;
      wr(BUF_ADDR_ADDR, 32'(address));
      wr(BUF_CMD_ADDR, (32'(1) << BUF_CMD_FETCH_Y_LSB) | (32'(t) << BUF_CMD_TENANT_LSB));
      for (int i = 0; i < 3; i++) begin
        rd(BUF_DATA0_ADDR + addr_t'(4*i), d);
        word[32*i +: 32] = d;
      end
    endtask

    task load_inputs(int t, layer_job j);
      logic [383:0] d;
      for (int kt = 0; kt < j.kt; kt++)
        for (int m = 0; m < j.vec.M; m++) begin
          d = '0;
          for (int r = 0; r < ROWS; r++)
            if (kt*ROWS+r < j.vec.K) d[r*8 +: 8] = j.vec.x[m*j.vec.K + kt*ROWS + r];
          store(t, BUF_CMD_STORE_X_LSB, j.x_base + kt*j.vec.M + m, d, 3);
        end
      for (int nt = 0; nt < j.nt; nt++) begin
        d = '0;
        for (int c = 0; c < COLS; c++)
          if (nt*COLS+c < j.vec.N) d[c*32 +: 32] = j.vec.bias[nt*COLS + c];
        store(t, BUF_CMD_STORE_BIAS_LSB, j.b_base + nt, d, 12);
        for (int kt = 0; kt < j.kt; kt++)
          for (int r = 0; r < ROWS; r++) begin
            int k = kt*ROWS + r;
            d = '0;
            for (int c = 0; c < COLS; c++)
              if (k < j.vec.K && nt*COLS+c < j.vec.N) d[c*8 +: 8] = j.vec.w[k*j.vec.N + nt*COLS + c];
            store(t, BUF_CMD_STORE_W_LSB, j.w_base + (nt*j.kt + kt)*ROWS + r, d, 3);
          end
      end
    endtask

    task fill_y(int t, layer_job j);
      for (int i = -1; i <= j.vec.M*j.nt; i++) store(t, BUF_CMD_STORE_Y_LSB, j.y_base + i, '1, 3);
    endtask

    task check_y(int t, layer_job j, string tag, bit expect_untouched = 0);
      logic [95:0] word;
      fetch(t, j.y_base - 1, word);
      if (word !== '1) `uvm_error("GUARD", $sformatf("%s tenant %0d %s: low guard changed", tag, t, j.name))
      for (int m = 0; m < j.vec.M; m++)
        for (int q = 0; q < j.nt; q++) begin
          fetch(t, j.y_base + m*j.nt + q, word);
          for (int c = 0; c < COLS; c++) begin
            int n = q*COLS + c;
            logic [7:0] exp = expect_untouched ? 8'hFF : j.vec.y_expected[m*j.vec.N + n];
            if ((n < j.vec.N || expect_untouched) && word[c*8 +: 8] !== exp)
              `uvm_error("YDATA", $sformatf("%s tenant %0d %s row=%0d word=%0d lane=%0d got=%h expected=%h",
                                           tag, t, j.name, m, q, c, word[c*8 +: 8], exp))
          end
          y_words++;
        end
      fetch(t, j.y_base + j.vec.M*j.nt, word);
      if (word !== '1) `uvm_error("GUARD", $sformatf("%s tenant %0d %s: high guard changed", tag, t, j.name))
    endtask

    task push_list(int t, layer_job jobs[$], int max_slices);
      wr(tb(t) + TENANT_LIST_OFS, 32'(1) << TENANT_LIST_CLEAR_LSB);
      foreach (jobs[i]) begin
        layer_job j = jobs[i];
        wr(tb(t) + TENANT_LAYER_M_OFS,   32'(j.vec.M));
        wr(tb(t) + TENANT_LAYER_KT_OFS,  32'(j.kt));
        wr(tb(t) + TENANT_LAYER_NT_OFS,  32'(j.nt));
        wr(tb(t) + TENANT_LAYER_N_OFS,   32'(j.vec.N));
        wr(tb(t) + TENANT_X_BASE_OFS,    32'(j.x_base));
        wr(tb(t) + TENANT_W_BASE_OFS,    32'(j.w_base));
        wr(tb(t) + TENANT_BIAS_BASE_OFS, 32'(j.b_base));
        wr(tb(t) + TENANT_Y_BASE_OFS,    32'(j.y_base));
        wr(tb(t) + TENANT_QUANT_OFS, (32'(j.vec.scale) << TENANT_QUANT_SCALE_LSB) |
                                     (32'(j.vec.shift) << TENANT_QUANT_SHIFT_LSB) |
                                     (32'(j.vec.relu != 0) << TENANT_QUANT_RELU_LSB));
        wr(tb(t) + TENANT_WORK_OFS, 32'(j.work));
        wr(tb(t) + TENANT_LIST_OFS, 32'(1) << TENANT_LIST_PUSH_LSB);
      end
      wr(tb(t) + TENANT_SETUP_OFS, 32'(max_slices) << TENANT_SETUP_MAX_SLICES_LSB);
    endtask

    task set_enable(int t, bit en);
      wr(tb(t) + TENANT_SETUP_OFS, 32'(en) << TENANT_SETUP_ENABLE_LSB);
    endtask

    // START, optionally a second START while busy, poll to DONE. Returns {total, A, B} cycles.
    task run(bit restart_while_busy, output int cyc [3]);
      logic [31:0] st;
      int polls = 0;
      wr(CTRL_ADDR, 32'(1) << CTRL_OVF_CLR_LSB);
      wr(CTRL_ADDR, 32'(1) << CTRL_START_LSB);
      rd(STATUS_ADDR, st);
      if (st[STATUS_DONE_LSB] !== 1'b0) `uvm_error("START", "DONE is still 1 after the START response")
      if (restart_while_busy) wr(CTRL_ADDR, 32'(1) << CTRL_START_LSB);   // must be ignored
      do begin
        repeat ($urandom_range(0, 40 * bus.max_gap)) @(negedge bus.clk);
        rd(STATUS_ADDR, st);
        if (++polls > 200000) `uvm_fatal("TIMEOUT", "run never finished")
      end while (st[STATUS_DONE_LSB] !== 1'b1);
      if (st[STATUS_OVF_LSB] !== 1'b0) `uvm_error("OVF", "accumulator overflow")
      begin
        logic [31:0] c;
        rd(CYCLES_ADDR, c); cyc[0] = c;
        rd(T0_CYCLES_ADDR, c); cyc[1] = c;
        rd(T1_CYCLES_ADDR, c); cyc[2] = c;
      end
      runs++;
    endtask

    // ---------------------------------------------------------------- expected CYCLES
    // What the board must print (results/m4.md). CYCLES counts from START, so it does not depend
    // on the bus. If an intended RTL change moves these, update this table and results/m4.md.
    function int golden(int mode, bit overlap, bit two);
      case ({variant[1:0], mode[1:0], overlap, two})
        {2'd0, 2'd0, 1'b0, 1'b1}: return 42864;  {2'd0, 2'd0, 1'b0, 1'b0}: return 21432;
        {2'd1, 2'd1, 1'b0, 1'b1}: return 30216;  {2'd1, 2'd1, 1'b0, 1'b0}: return 17131;
        {2'd2, 2'd2, 1'b1, 1'b1}: return 15662;  {2'd2, 2'd2, 1'b1, 1'b0}: return 11216;
        {2'd2, 2'd3, 1'b1, 1'b1}: return 15662;  {2'd2, 2'd3, 1'b1, 1'b0}: return 11216;
        {2'd2, 2'd0, 1'b1, 1'b1}: return 22431;  {2'd2, 2'd0, 1'b1, 1'b0}: return 11216;
        {2'd2, 2'd2, 1'b0, 1'b1}: return 27365;  {2'd2, 2'd2, 1'b0, 1'b0}: return 17131;
        default: return -1;
      endcase
    endfunction

    task check_cycles(int got, int mode, bit overlap, bit two, string tag);
      int exp = golden(mode, overlap, two);
      if (exp < 0) `uvm_warning("CYCLES", $sformatf("%s: no expected CYCLES for this case", tag))
      else if (got != exp) `uvm_error("CYCLES", $sformatf("%s lenet x%0d: CYCLES %0d, expected %0d", tag, two ? 2 : 1, got, exp))
    endtask

    // ---------------------------------------------------------------- one scenario
    // Loads both tenants, runs A+B (fast bus), reruns with a slow bus, checks, then A alone.
    task scenario(int asked_mode, bit asked_overlap, string tag);
      int mode;
      bit overlap;
      layer_job a[$], b[$];
      int c1 [3], c2 [3], c3 [3];
      logic [31:0] r;
      x_ptr = 0; w_ptr = 0; b_ptr = 0; y_ptr = 1;
      lenet(a);
      if (variant == 0) lenet(b, a);      // M2: one buffer set, B shares A's inputs
      else begin
        x_ptr = 0; w_ptr = 0; b_ptr = 0; y_ptr = 1;
        lenet(b);
      end
      bus.max_gap = 0;
      wr(MODE_ADDR, (32'(asked_mode) << MODE_MODE_LSB) | (32'(asked_overlap) << MODE_OVERLAP_LSB));
      rd(MODE_ADDR, r);
      mode    = r[MODE_MODE_LSB +: MODE_MODE_W];   // what the bitstream really runs (paper, M2: fixed)
      overlap = r[MODE_OVERLAP_LSB];
      begin
        int exp_mode = variant == 2 ? asked_mode : variant;
        bit exp_ov   = variant == 2 ? asked_overlap : 0;
        if (r[MODE_MODE_LSB +: MODE_MODE_W] != exp_mode || r[MODE_OVERLAP_LSB] != exp_ov)
          `uvm_error("MODE", $sformatf("variant %0d: MODE reads %h", variant, r))
      end
      if (!loaded) begin                  // same layout every scenario: load X, W, bias once
        foreach (a[i]) load_inputs(0, a[i]);
        if (variant != 0) foreach (b[i]) load_inputs(1, b[i]);
        loaded = 1;
      end
      foreach (a[i]) fill_y(0, a[i]);
      foreach (b[i]) fill_y(variant == 0 ? 0 : 1, b[i]);
      push_list(0, a, 0);
      push_list(1, b, 0);
      set_enable(0, 1);
      set_enable(1, 1);

      run(0, c1);
      foreach (a[i]) check_y(0, a[i], tag);
      foreach (b[i]) check_y(variant == 0 ? 0 : 1, b[i], tag);
      $display("CYCLES variant=%0d mode=%0d overlap=%0d lenet x2 A=%0d B=%0d total=%0d",
               variant, mode, overlap, c1[1], c1[2], c1[0]);
      check_cycles(c1[0], mode, overlap, 1, tag);

      // same lists again: slow random bus, slow polling, a stray START while busy
      foreach (a[i]) fill_y(0, a[i]);
      foreach (b[i]) fill_y(variant == 0 ? 0 : 1, b[i]);
      bus.max_gap = 3;
      run(1, c2);
      bus.max_gap = 0;
      if (c2 != c1) `uvm_error("CYCLES", $sformatf("%s: rerun with a slow bus gave %p, first run %p", tag, c2, c1))
      foreach (a[i]) check_y(0, a[i], {tag, "-rerun"});
      foreach (b[i]) check_y(variant == 0 ? 0 : 1, b[i], {tag, "-rerun"});

      // A alone: B's results must not be written
      foreach (b[i]) fill_y(variant == 0 ? 0 : 1, b[i]);
      set_enable(1, 0);
      run(0, c3);
      foreach (a[i]) check_y(0, a[i], {tag, "-alone"});
      foreach (b[i]) check_y(variant == 0 ? 0 : 1, b[i], {tag, "-alone"}, 1);
      $display("CYCLES variant=%0d mode=%0d overlap=%0d lenet x1 total=%0d", variant, mode, overlap, c3[0]);
      check_cycles(c3[0], mode, overlap, 0, {tag, "-alone"});
    endtask

    virtual task scenarios();
    endtask

    task run_phase(uvm_phase phase);
      logic [31:0] info;
      phase.raise_objection(this);
      $root.tb_top.sel = variant;
      bus.rst_n = 0;
      repeat (3) @(negedge bus.clk);
      bus.rst_n = 1;
      rd(INFO_ADDR, info);
      if (info[INFO_VERSION_LSB +: INFO_VERSION_W] != REGMAP_VERSION || info[INFO_VARIANT_LSB +: INFO_VARIANT_W] != variant ||
          info[INFO_ROWS_LSB +: INFO_ROWS_W] != ROWS || info[INFO_COLS_LSB +: INFO_COLS_W] != COLS)
        `uvm_error("INFO", $sformatf("INFO = %h", info))
      scenarios();
      phase.drop_objection(this);
    endtask

    function void report_phase(uvm_phase phase);
      uvm_report_server server = uvm_report_server::get_server();
      int errors = server.get_severity_count(UVM_ERROR) + server.get_severity_count(UVM_FATAL);
      bit ok = errors == 0 && runs > 0;
      $display("%s mt_top.%s seed=%0d variant=%0d runs=%0d Y_words=%0d axil_writes=%0d axil_reads=%0d errors=%0d",
               ok ? "PASS" : "FAIL", get_type_name(), seed, variant, runs, y_words, bus.writes, bus.reads, errors);
    endfunction
  endclass

  class mt_top_m2_test extends mt_top_base_test;
    `uvm_component_utils(mt_top_m2_test)
    function new(string name, uvm_component parent);
      super.new(name, parent);
      variant = 0;
    endfunction
    task scenarios();
      scenario(0, 0, "m2");
    endtask
  endclass

  class mt_top_paper_test extends mt_top_base_test;
    `uvm_component_utils(mt_top_paper_test)
    function new(string name, uvm_component parent);
      super.new(name, parent);
      variant = 1;
    endfunction
    task scenarios();
      scenario(2, 1, "paper");          // MODE write must be ignored: still mode 1, no overlap
    endtask
  endclass

  class mt_top_ours_test extends mt_top_base_test;
    `uvm_component_utils(mt_top_ours_test)
    function new(string name, uvm_component parent);
      super.new(name, parent);
      variant = 2;
    endfunction
    task scenarios();
      scenario(2, 1, "ours-equal");
      scenario(3, 1, "ours-dynamic");
      scenario(0, 1, "ours-sequential");
      scenario(2, 0, "ours-equal-no-overlap");
    endtask
  endclass
endpackage : mt_top_pkg
