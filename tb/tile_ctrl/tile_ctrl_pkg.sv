// tile_ctrl_pkg.sv - UVM environment for tile_ctrl (the layer sequencer that sends the
// datapath one command per (nt, kt) pass).
//
// One sequence item = one layer config (M, KT, NT, N, bases, requant settings). The driver
// plays everything around the DUT: it pulses start, scrambles the cfg inputs once the layer
// has started (so the DUT must use what it latched), and plays the datapath: cmd_ready is high
// only while the model is idle (and randomly held low, which is legal), and each accepted
// command is answered with a one-cycle dp_done after a random pass time.
//
// The monitor sends one snapshot per clock. The scoreboard models the SPEC, not the RTL:
// from the config it builds the expected command list (D3 loop order and the address rules
// in docs/datapath.md) and checks every hand-off (cmd_valid && cmd_ready) against it, plus:
//   - no command is offered while a pass is still in flight,
//   - done rises only after every command has been handed off and finished, and only then,
//   - an empty layer (M, KT or NT = 0) sends nothing and finishes at once.
// The handshake rules (hold and stability while not ready, field ranges) are SVA.
//
// Every test ends with exactly one line:  PASS tile_ctrl.<test> seed=<s> ...  or  FAIL ...

`include "uvm_macros.svh"

package tile_ctrl_pkg;
  import uvm_pkg::*;

  localparam int ROWS      = dnn_pkg::ROWS;
  localparam int COLS      = dnn_pkg::COLS;
  localparam int DIM_W     = 16;
  localparam int ADDR_W    = 12;
  localparam int ACC_DEPTH = 1024;
  localparam int M_W       = $clog2(ACC_DEPTH+1);
  localparam int N_W       = $clog2(COLS+1);

  typedef logic [ADDR_W-1:0]           addr_t;
  typedef logic [dnn_pkg::SCALE_W-1:0] scale_t;
  typedef logic [dnn_pkg::SHIFT_W-1:0] shift_t;
  typedef virtual tile_ctrl_if #(DIM_W, ADDR_W, ACC_DEPTH, COLS) vif_t;

  // ------------------------------------------------------------------ layer item
  class tile_ctrl_item extends uvm_sequence_item;
    int unsigned m, kt, nt, n;
    addr_t       x_base, w_base, b_base, y_base;
    scale_t      scale;
    shift_t      shift;
    bit          relu;
    `uvm_object_utils(tile_ctrl_item)
    function new(string name = "tile_ctrl_item"); super.new(name); endfunction
    function string convert2string();
      return $sformatf("M=%0d KT=%0d NT=%0d N=%0d x=%0d w=%0d b=%0d y=%0d scale=%0d shift=%0d relu=%0b",
                       m, kt, nt, n, x_base, w_base, b_base, y_base, scale, shift, relu);
    endfunction
  endclass

  // one command, as the datapath sees it
  typedef struct {
    addr_t       x_base, w_base, bias_addr, y_base, y_stride;
    int unsigned m, n;
    bit          first_k, last_k;
    scale_t      scale;
    shift_t      shift;
    bit          relu;
  } cmd_t;

  function automatic string cmd2str(cmd_t c);
    return $sformatf("x=%0d w=%0d b=%0d y=%0d stride=%0d m=%0d n=%0d first=%0b last=%0b scale=%0d shift=%0d relu=%0b",
                     c.x_base, c.w_base, c.bias_addr, c.y_base, c.y_stride, c.m, c.n,
                     c.first_k, c.last_k, c.scale, c.shift, c.relu);
  endfunction

  // one clock of DUT activity, sampled on the rising edge
  class tile_ctrl_snap extends uvm_object;
    longint unsigned cycle;
    bit     start, busy, done;
    int unsigned cfg_m, cfg_kt, cfg_nt, cfg_n;
    addr_t  cfg_x_base, cfg_w_base, cfg_b_base, cfg_y_base;
    scale_t cfg_scale;
    shift_t cfg_shift;
    bit     cfg_relu;
    bit     cmd_valid, cmd_ready, dp_done;
    cmd_t   cmd;
    `uvm_object_utils(tile_ctrl_snap)
    function new(string name = "tile_ctrl_snap"); super.new(name); endfunction
  endclass

  // ------------------------------------------------------------------ sequences
  class tile_ctrl_base_seq extends uvm_sequence #(tile_ctrl_item);
    int unsigned n_layers;
    `uvm_object_utils(tile_ctrl_base_seq)
    function new(string name = "tile_ctrl_base_seq"); super.new(name); endfunction

    // n = 0 means "full width": N = NT*COLS
    task layer(int unsigned m, int unsigned kt, int unsigned nt, int unsigned n = 0,
               int unsigned x_base = 0, int unsigned w_base = 0, int unsigned b_base = 0,
               int unsigned y_base = 0);
      tile_ctrl_item it = tile_ctrl_item::type_id::create("it");
      start_item(it);
      it.m = m; it.kt = kt; it.nt = nt;
      it.n = (n != 0) ? n : nt * COLS;
      it.x_base = addr_t'(x_base); it.w_base = addr_t'(w_base);
      it.b_base = addr_t'(b_base); it.y_base = addr_t'(y_base);
      it.scale = scale_t'($urandom); it.shift = shift_t'($urandom); it.relu = $urandom;
      finish_item(it);
      n_layers++;
    endtask

    task rand_layer(int unsigned max_m, int unsigned max_t);
      int unsigned nt = $urandom_range(1, max_t);
      layer($urandom_range(1, max_m), $urandom_range(1, max_t), nt,
            $urandom_range((nt - 1) * COLS + 1, nt * COLS),
            $urandom, $urandom, $urandom, $urandom);
    endtask
  endclass

  // Directed: the shapes that stress the loop boundaries, plus empty layers.
  class tile_ctrl_directed_seq extends tile_ctrl_base_seq;
    `uvm_object_utils(tile_ctrl_directed_seq)
    function new(string name = "tile_ctrl_directed_seq"); super.new(name); endfunction
    task body();
      layer(1, 1, 1);                              // smallest layer: one pass, first and last
      layer(3, 1, 1, 5, 7, 100, 3, 50);            // one pass, narrow N, non-zero bases
      layer(4, 3, 1, 0, 0, 0, 0, 0);               // K tiles only: first/last on different passes
      layer(4, 1, 3, 0, 10, 20, 30, 40);           // N tiles only: first and last on every pass
      layer(5, 3, 2, 13, 200, 300, 5, 400);        // full nest, last N tile is 1 column wide
      layer(9, 2, 3, 30, 1, 2, 3, 4);              // last N tile 6 columns wide
      layer(1, 4, 4);                              // M = 1: 16 short passes back to back
      layer(ACC_DEPTH, 2, 1, 7);                   // M at the accumulator limit
      layer(300, 3, 2, 0, 4000, 4080, 4095, 4094); // addresses wrap at 2^ADDR_W
      layer(0, 2, 2);                              // empty layers: done at once, no commands
      layer(3, 0, 1);
      layer(3, 1, 0);
      layer(6, 2, 3, 25, 1, 2, 3, 4);              // normal layer right after the empty ones
    endtask
  endclass

  // Random: random shapes, widths and bases.
  class tile_ctrl_random_seq extends tile_ctrl_base_seq;
    int unsigned n = 30, max_m = 64, max_t = 4;
    `uvm_object_utils(tile_ctrl_random_seq)
    function new(string name = "tile_ctrl_random_seq"); super.new(name); endfunction
    task body();
      repeat (n) rand_layer(max_m, max_t);
    endtask
  endclass

  // ------------------------------------------------------------------ driver (plays the datapath)
  class tile_ctrl_driver extends uvm_driver #(tile_ctrl_item);
    vif_t        vif;
    int unsigned pct_hold     = 30;  // chance cmd_ready stays low on an idle cycle
    int unsigned max_pass     = 8;   // dp_done comes 1..max_pass+1 cycles after the hand-off
    int unsigned pct_spurious = 20;  // chance of a stray start pulse while a layer runs
    longint unsigned timeout  = 200000;
    `uvm_component_utils(tile_ctrl_driver)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(vif_t)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "no vif")
    endfunction

    task run_phase(uvm_phase phase);
      vif.start <= 0; vif.cmd_ready <= 0; vif.dp_done <= 0;
      scramble_cfg();
      @(posedge vif.rst_n);
      fork drive_dp(); join_none
      forever begin
        tile_ctrl_item it;
        seq_item_port.get_next_item(it);
        run_layer(it);
        seq_item_port.item_done();
      end
    endtask

    task scramble_cfg();
      vif.cfg_m <= $urandom; vif.cfg_kt <= $urandom; vif.cfg_nt <= $urandom; vif.cfg_n <= $urandom;
      vif.cfg_x_base <= $urandom; vif.cfg_w_base <= $urandom; vif.cfg_b_base <= $urandom;
      vif.cfg_y_base <= $urandom; vif.cfg_scale <= $urandom; vif.cfg_shift <= $urandom;
      vif.cfg_relu <= $urandom;
    endtask

    task run_layer(tile_ctrl_item it);
      longint unsigned waited = 0;
      do @(negedge vif.clk); while (vif.busy !== 1'b0);
      vif.start <= 1;
      vif.cfg_m <= it.m; vif.cfg_kt <= it.kt; vif.cfg_nt <= it.nt; vif.cfg_n <= it.n;
      vif.cfg_x_base <= it.x_base; vif.cfg_w_base <= it.w_base; vif.cfg_b_base <= it.b_base;
      vif.cfg_y_base <= it.y_base; vif.cfg_scale <= it.scale; vif.cfg_shift <= it.shift;
      vif.cfg_relu <= it.relu;
      @(negedge vif.clk);
      vif.start <= 0;
      scramble_cfg();                              // the DUT must use what it latched
      while (!(vif.done === 1'b1 && vif.busy === 1'b0)) begin
        @(negedge vif.clk);
        vif.start <= ($urandom_range(0, 99) < pct_spurious) && (vif.busy === 1'b1);
        if (++waited > timeout) `uvm_fatal("TIMEOUT", $sformatf("layer never finished: %s", it.convert2string()))
      end
      vif.start <= 0;
    endtask

    // Datapath model (docs/datapath.md): cmd_ready only while idle; a taken command runs for a
    // while, then dp_done pulses for one cycle and the model is idle again (ready may be high in
    // that same cycle, like the real datapath).
    task drive_dp();
      bit          inflight = 0;
      int unsigned left = 0;
      forever begin
        bit taken;
        @(posedge vif.clk);
        taken = (vif.cmd_valid === 1'b1 && vif.cmd_ready === 1'b1);
        @(negedge vif.clk);
        vif.dp_done <= 0;
        if (taken) begin
          inflight = 1;
          left = $urandom_range(0, max_pass);
        end else if (inflight) begin
          if (left == 0) begin vif.dp_done <= 1; inflight = 0; end
          else left--;
        end
        vif.cmd_ready <= !inflight && ($urandom_range(0, 99) >= pct_hold);
      end
    endtask
  endclass

  // ------------------------------------------------------------------ monitor
  class tile_ctrl_monitor extends uvm_monitor;
    vif_t vif;
    uvm_analysis_port #(tile_ctrl_snap) ap;
    `uvm_component_utils(tile_ctrl_monitor)
    function new(string name, uvm_component parent); super.new(name, parent); ap = new("ap", this); endfunction
    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(vif_t)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "no vif")
    endfunction
    task run_phase(uvm_phase phase);
      longint unsigned cyc = 0;
      forever begin
        tile_ctrl_snap s;
        @(posedge vif.clk);
        if (vif.rst_n !== 1'b1) continue;
        s = tile_ctrl_snap::type_id::create("s");
        s.cycle = ++cyc;
        s.start = vif.start; s.busy = vif.busy; s.done = vif.done;
        s.cfg_m = vif.cfg_m; s.cfg_kt = vif.cfg_kt; s.cfg_nt = vif.cfg_nt; s.cfg_n = vif.cfg_n;
        s.cfg_x_base = vif.cfg_x_base; s.cfg_w_base = vif.cfg_w_base; s.cfg_b_base = vif.cfg_b_base;
        s.cfg_y_base = vif.cfg_y_base; s.cfg_scale = vif.cfg_scale; s.cfg_shift = vif.cfg_shift;
        s.cfg_relu = vif.cfg_relu;
        s.cmd_valid = vif.cmd_valid; s.cmd_ready = vif.cmd_ready; s.dp_done = vif.dp_done;
        s.cmd.x_base = vif.cmd_x_base; s.cmd.w_base = vif.cmd_w_base; s.cmd.bias_addr = vif.cmd_bias_addr;
        s.cmd.y_base = vif.cmd_y_base; s.cmd.y_stride = vif.cmd_y_stride;
        s.cmd.m = vif.cmd_m; s.cmd.n = vif.cmd_n;
        s.cmd.first_k = vif.cmd_first_k; s.cmd.last_k = vif.cmd_last_k;
        s.cmd.scale = vif.cmd_scale; s.cmd.shift = vif.cmd_shift; s.cmd.relu = vif.cmd_relu;
        ap.write(s);
      end
    endtask
  endclass

  // ------------------------------------------------------------------ reference model + scoreboard
  class tile_ctrl_scoreboard extends uvm_scoreboard;
    uvm_analysis_imp #(tile_ctrl_snap, tile_ctrl_scoreboard) imp;

    // current layer
    bit          active, empty_pending, inflight, prev_done;
    cmd_t        cmd_exp[$];
    int unsigned n_passes, passes_done;

    // totals
    int unsigned n_layers, n_cmds, n_done_pulses, n_holds, n_narrow, n_errors;
    `uvm_component_utils(tile_ctrl_scoreboard)
    function new(string name, uvm_component parent); super.new(name, parent); imp = new("imp", this); endfunction

    function void err(string msg, tile_ctrl_snap s);
      n_errors++;
      `uvm_error("SB", $sformatf("cycle %0d: %s", s.cycle, msg))
    endfunction

    // Build the expected command list from the D3 loop order and docs/datapath.md.
    function void start_layer(tile_ctrl_snap s);
      int unsigned m = s.cfg_m, kt = s.cfg_kt, nt = s.cfg_nt, n = s.cfg_n;
      cmd_exp.delete(); passes_done = 0; inflight = 0;
      if (m == 0 || kt == 0 || nt == 0) begin empty_pending = 1; return; end
      active = 1;
      n_passes = kt * nt;
      for (int unsigned j = 0; j < nt; j++)
        for (int unsigned k = 0; k < kt; k++) begin
          cmd_t c;
          c.x_base    = addr_t'(s.cfg_x_base + k * m);
          c.w_base    = addr_t'(s.cfg_w_base + (j * kt + k) * ROWS);
          c.bias_addr = addr_t'(s.cfg_b_base + j);
          c.y_base    = addr_t'(s.cfg_y_base + j);
          c.y_stride  = addr_t'(nt);
          c.m         = m;
          c.n         = (n - j * COLS >= COLS) ? COLS : n - j * COLS;
          c.first_k   = (k == 0);
          c.last_k    = (k == kt - 1);
          c.scale     = s.cfg_scale;
          c.shift     = s.cfg_shift;
          c.relu      = s.cfg_relu;
          cmd_exp.push_back(c);
        end
    endfunction

    function void write(tile_ctrl_snap s);
      // an empty layer finishes on its start edge: done high, nothing else
      if (empty_pending) begin
        empty_pending = 0;
        if (!(s.done && !s.busy)) err("empty layer: expected done=1 busy=0 right after start", s);
        n_layers++;
      end

      if (s.start && !s.busy) begin
        if (active) err("start accepted while a layer is still running", s);
        start_layer(s);
        prev_done = 1;   // done drops on this edge; a rise is only legal after the layer finishes
        return;
      end

      if (!active) begin
        if (s.cmd_valid) err($sformatf("command with no layer running: %s", cmd2str(s.cmd)), s);
        prev_done = s.done;
        return;
      end

      if (!s.busy && !s.done) err("busy dropped before the layer finished", s);

      // only one pass at a time: nothing new is offered until the datapath reports done
      if (s.cmd_valid && inflight) err("command offered while the previous pass is still running", s);
      if (s.cmd_valid && !s.cmd_ready) n_holds++;

      if (s.dp_done && inflight) begin inflight = 0; passes_done++; n_done_pulses++; end

      if (s.cmd_valid && s.cmd_ready) begin
        n_cmds++;
        inflight = 1;
        if (s.cmd.n < COLS) n_narrow++;
        if (cmd_exp.size() == 0) err($sformatf("extra command: %s", cmd2str(s.cmd)), s);
        else begin
          cmd_t e = cmd_exp.pop_front();
          if (s.cmd != e)
            err($sformatf("command\n  got      %s\n  expected %s", cmd2str(s.cmd), cmd2str(e)), s);
        end
      end

      // done: only after every pass has been handed off and finished
      if (s.done && !prev_done) begin
        if (cmd_exp.size() != 0) err($sformatf("done with %0d commands never sent", cmd_exp.size()), s);
        if (inflight) err("done while a pass is still running", s);
        if (passes_done != n_passes) err($sformatf("done after %0d of %0d passes", passes_done, n_passes), s);
        if (s.busy) err("done and busy both high", s);
        active = 0; n_layers++;
      end
      prev_done = s.done;
    endfunction

    function void check_phase(uvm_phase phase);
      if (active) `uvm_error("SB", "test ended with a layer still running")
    endfunction
  endclass

`ifndef VERILATOR
  // ------------------------------------------------------------------ coverage (xsim only)
  class tile_ctrl_coverage extends uvm_subscriber #(tile_ctrl_item);
    tile_ctrl_item it;
    covergroup cg;
      cp_m:  coverpoint it.m  { bins zero = {0}; bins one = {1}; bins small = {[2:12]}; bins big = {[13:$]}; }
      cp_kt: coverpoint it.kt { bins zero = {0}; bins one = {1}; bins many = {[2:$]}; }
      cp_nt: coverpoint it.nt { bins zero = {0}; bins one = {1}; bins many = {[2:$]}; }
      cp_narrow: coverpoint (it.n != it.nt * COLS) { bins full = {0}; bins narrow = {1}; }
      x_tiles: cross cp_kt, cp_nt;
    endgroup
    `uvm_component_utils(tile_ctrl_coverage)
    function new(string name, uvm_component parent); super.new(name, parent); cg = new(); endfunction
    function void write(tile_ctrl_item t); it = t; cg.sample(); endfunction
  endclass
`endif

  // ------------------------------------------------------------------ env
  class tile_ctrl_env extends uvm_env;
    tile_ctrl_driver                drv;
    tile_ctrl_monitor               mon;
    tile_ctrl_scoreboard            sb;
    uvm_sequencer #(tile_ctrl_item) sqr;
    `uvm_component_utils(tile_ctrl_env)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    function void build_phase(uvm_phase phase);
      drv = tile_ctrl_driver::type_id::create("drv", this);
      mon = tile_ctrl_monitor::type_id::create("mon", this);
      sb  = tile_ctrl_scoreboard::type_id::create("sb", this);
      sqr = uvm_sequencer#(tile_ctrl_item)::type_id::create("sqr", this);
    endfunction
    function void connect_phase(uvm_phase phase);
      drv.seq_item_port.connect(sqr.seq_item_export);
      mon.ap.connect(sb.imp);
    endfunction
  endclass

  // ------------------------------------------------------------------ tests
  class tile_ctrl_base_test extends uvm_test;
    tile_ctrl_env env;
    int unsigned  seed, n_sent, min_holds;
    `uvm_component_utils(tile_ctrl_base_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    function void build_phase(uvm_phase phase);
      if (!$value$plusargs("SEED=%d", seed)) seed = 0;
      env = tile_ctrl_env::type_id::create("env", this);
    endfunction
    virtual task run_seq(); endtask
    task run_phase(uvm_phase phase);
      phase.raise_objection(this);
      `uvm_info("SEED", $sformatf("seed=%0d", seed), UVM_NONE)
      run_seq();
      repeat (5) @(posedge env.drv.vif.clk);
      phase.drop_objection(this);
    endtask
    function void report_phase(uvm_phase phase);
      uvm_report_server rs = uvm_report_server::get_server();
      int errs = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);
      bit ok = (errs == 0) && (n_sent > 0) && (env.sb.n_layers == n_sent) && (env.sb.n_cmds > 0)
               && (env.sb.n_done_pulses == env.sb.n_cmds) && (env.sb.n_holds >= min_holds);
      $display("%s tile_ctrl.%s seed=%0d layers=%0d cmds=%0d narrow_n=%0d dp_done=%0d hold_cycles=%0d errors=%0d",
               ok ? "PASS" : "FAIL", get_type_name(), seed, env.sb.n_layers, env.sb.n_cmds,
               env.sb.n_narrow, env.sb.n_done_pulses, env.sb.n_holds, errs);
    endfunction
  endclass

  class tile_ctrl_directed_test extends tile_ctrl_base_test;
    `uvm_component_utils(tile_ctrl_directed_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    task run_seq();
      tile_ctrl_directed_seq seq = tile_ctrl_directed_seq::type_id::create("seq");
      env.drv.pct_hold = 0; env.drv.max_pass = 0;   // first pass: fastest possible datapath
      seq.start(env.sqr);
      n_sent = seq.n_layers;
      seq = tile_ctrl_directed_seq::type_id::create("seq2");
      env.drv.pct_hold = 40; env.drv.max_pass = 10; // same shapes again with a slow datapath
      seq.start(env.sqr);
      n_sent += seq.n_layers;
      min_holds = 1;
    endtask
  endclass

  class tile_ctrl_random_test extends tile_ctrl_base_test;
    `uvm_component_utils(tile_ctrl_random_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    task run_seq();
      tile_ctrl_random_seq seq = tile_ctrl_random_seq::type_id::create("seq");
      env.drv.pct_hold = $urandom_range(0, 60);
      env.drv.max_pass = $urandom_range(0, 20);
      seq.start(env.sqr);
      n_sent = seq.n_layers;
    endtask
  endclass

  // A datapath that is rarely ready and slow to finish: every command has to wait.
  class tile_ctrl_backpressure_test extends tile_ctrl_base_test;
    `uvm_component_utils(tile_ctrl_backpressure_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    task run_seq();
      tile_ctrl_random_seq seq = tile_ctrl_random_seq::type_id::create("seq");
      seq.n = 20; seq.max_m = 20; seq.max_t = 3;
      env.drv.pct_hold = 85; env.drv.max_pass = 40;
      seq.start(env.sqr);
      n_sent = seq.n_layers;
      min_holds = 100;
    endtask
  endclass

endpackage : tile_ctrl_pkg
