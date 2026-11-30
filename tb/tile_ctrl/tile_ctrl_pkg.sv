// tile_ctrl_pkg.sv - UVM environment for tile_ctrl (walks one layer through the array).
//
// One sequence item = one layer config (M, KT, NT, bases, column mask). The driver
// plays everything around the DUT: it pulses start, scrambles the cfg inputs once the
// layer has started (so the DUT must have latched them), drives the global en with a
// stall pattern, and answers each finished output row with a y_row_done pulse.
//
// The monitor sends one snapshot per clock. The scoreboard models the SPEC, not the
// RTL: from the config it builds the W read order, the X read order and the feed
// tags (D3 loop order, buffer layout in the tile_ctrl header), and checks the cycle
// ordering rules:
//   - each w_swap comes after exactly ROWS weight loads for that tile,
//   - at least ROWS+COLS en cycles separate the previous tile's last X read from the
//     swap (the last MAC of that row lands in the bottom-right PE ROWS+COLS en cycles
//     after the read),
//   - each X read pairs with exactly one feed tag, consumed on an en cycle,
//   - done rises only after every output row is written, and only then.
//
// Every test ends with exactly one line:  PASS tile_ctrl.<test> seed=<s> ...  or  FAIL ...

`include "uvm_macros.svh"

package tile_ctrl_pkg;
  import uvm_pkg::*;

  localparam int ROWS    = dnn_pkg::ROWS;
  localparam int COLS    = dnn_pkg::COLS;
  localparam int DIM_W   = 16;
  localparam int BUF_AW  = 12;
  localparam int ACC_AW  = 10;
  localparam int DRAIN_W = $clog2(ROWS + COLS + 1);   // width of the DUT's drain_cnt (for the SVA bind)
  localparam int MIN_GAP = ROWS + COLS;               // en cycles from last X read to the next swap

  typedef logic [BUF_AW-1:0] baddr_t;
  typedef logic [ACC_AW-1:0] aaddr_t;
  typedef logic [COLS-1:0]   mask_t;
  typedef virtual tile_ctrl_if #(COLS, DIM_W, BUF_AW, ACC_AW) vif_t;

  typedef enum {EN_ALWAYS, EN_RANDOM, EN_BURST, EN_ALTERNATE} en_mode_e;

  // ------------------------------------------------------------------ layer item
  class tile_ctrl_item extends uvm_sequence_item;
    int unsigned m, kt, nt;
    baddr_t      x_base, w_base, b_base, y_base;
    aaddr_t      acc_base;
    mask_t       mask;
    `uvm_object_utils(tile_ctrl_item)
    function new(string name = "tile_ctrl_item"); super.new(name); endfunction
    function string convert2string();
      return $sformatf("M=%0d KT=%0d NT=%0d x=%0d w=%0d b=%0d y=%0d acc=%0d mask=%h",
                       m, kt, nt, x_base, w_base, b_base, y_base, acc_base, mask);
    endfunction
  endclass

  // one clock of DUT activity, sampled on the rising edge
  class tile_ctrl_snap extends uvm_object;
    longint unsigned cycle;
    bit     start, busy, done, en, y_row_done;
    int unsigned cfg_m, cfg_kt, cfg_nt;
    baddr_t cfg_x_base, cfg_w_base, cfg_b_base, cfg_y_base;
    aaddr_t cfg_acc_base;
    mask_t  cfg_col_mask, mul_en;
    bit     w_rd_en, w_load, w_swap, x_rd_en;
    baddr_t w_rd_addr, x_rd_addr;
    bit     feed_valid, feed_first, feed_last;
    aaddr_t feed_acc_addr;
    baddr_t feed_b_addr, feed_y_addr;
    `uvm_object_utils(tile_ctrl_snap)
    function new(string name = "tile_ctrl_snap"); super.new(name); endfunction
  endclass

  // expected feed tag for one X row
  typedef struct {
    bit     first, last;
    aaddr_t acc;
    baddr_t b, y;
  } tag_t;

  // ------------------------------------------------------------------ sequences
  class tile_ctrl_base_seq extends uvm_sequence #(tile_ctrl_item);
    int unsigned n_layers;
    `uvm_object_utils(tile_ctrl_base_seq)
    function new(string name = "tile_ctrl_base_seq"); super.new(name); endfunction

    task layer(int unsigned m, int unsigned kt, int unsigned nt,
               int unsigned x_base = 0, int unsigned w_base = 0, int unsigned b_base = 0,
               int unsigned y_base = 0, int unsigned acc_base = 0, mask_t mask = '1);
      tile_ctrl_item it = tile_ctrl_item::type_id::create("it");
      start_item(it);
      it.m = m; it.kt = kt; it.nt = nt;
      it.x_base = baddr_t'(x_base); it.w_base = baddr_t'(w_base); it.b_base = baddr_t'(b_base);
      it.y_base = baddr_t'(y_base); it.acc_base = aaddr_t'(acc_base); it.mask = mask;
      finish_item(it);
      n_layers++;
    endtask

    task rand_layer(int unsigned max_m, int unsigned max_t);
      layer($urandom_range(1, max_m), $urandom_range(1, max_t), $urandom_range(1, max_t),
            $urandom, $urandom, $urandom, $urandom, $urandom,
            ($urandom_range(0, 3) == 0) ? mask_t'($urandom) : '1);
    endtask
  endclass

  // Directed: the shapes that stress the loop boundaries, plus empty layers.
  class tile_ctrl_directed_seq extends tile_ctrl_base_seq;
    `uvm_object_utils(tile_ctrl_directed_seq)
    function new(string name = "tile_ctrl_directed_seq"); super.new(name); endfunction
    task body();
      layer(1, 1, 1);                              // smallest layer: one tile, one row
      layer(3, 1, 1, 7, 100, 3, 50, 9);            // one tile, non-zero bases
      layer(4, 3, 1, 0, 0, 0, 0, 0);               // K tiles only: first/last on different tiles
      layer(4, 1, 3, 10, 20, 30, 40, 50);          // N tiles only: first and last on every row
      layer(5, 3, 2, 200, 300, 5, 400, 100);       // full nest
      layer(1, 4, 4);                              // M = 1: drain-dominated, 16 tiles back to back
      layer(2, 2, 2, 4090, 4080, 4095, 4093, 1020, 12'h5a5);  // addresses wrap at 2^BUF_AW / 2^ACC_AW
      layer(0, 2, 2);                              // empty layers: done at once, no reads
      layer(3, 0, 1);
      layer(3, 1, 0);
      layer(6, 2, 3, 1, 2, 3, 4, 5);               // normal layer right after the empty ones
    endtask
  endclass

  // Random: random shapes and bases.
  class tile_ctrl_random_seq extends tile_ctrl_base_seq;
    int unsigned n = 30, max_m = 40, max_t = 4;
    `uvm_object_utils(tile_ctrl_random_seq)
    function new(string name = "tile_ctrl_random_seq"); super.new(name); endfunction
    task body();
      repeat (n) rand_layer(max_m, max_t);
    endtask
  endclass

  // ------------------------------------------------------------------ driver (plays the datapath)
  class tile_ctrl_driver extends uvm_driver #(tile_ctrl_item);
    vif_t        vif;
    en_mode_e    en_mode   = EN_RANDOM;
    int unsigned pct_en    = 70;    // EN_RANDOM: chance en is high
    int unsigned pct_burst = 15;    // EN_BURST: chance a stall run starts
    int unsigned max_burst = 8;
    int unsigned max_y_lat = 6;     // y_row_done comes 1..max_y_lat cycles after the last-K feed
    int unsigned pct_spurious = 20; // chance of a stray start pulse while a layer runs
    longint unsigned timeout = 200000;
    `uvm_component_utils(tile_ctrl_driver)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(vif_t)::get(this, "", "vif", vif)) `uvm_fatal("NOVIF", "no vif")
    endfunction

    task run_phase(uvm_phase phase);
      vif.start <= 0; vif.en <= 0; vif.y_row_done <= 0;
      scramble_cfg();
      @(posedge vif.rst_n);
      fork drive_en(); drive_y(); join_none
      forever begin
        tile_ctrl_item it;
        seq_item_port.get_next_item(it);
        run_layer(it);
        seq_item_port.item_done();
      end
    endtask

    task scramble_cfg();
      vif.cfg_m <= $urandom; vif.cfg_kt <= $urandom; vif.cfg_nt <= $urandom;
      vif.cfg_x_base <= $urandom; vif.cfg_w_base <= $urandom; vif.cfg_b_base <= $urandom;
      vif.cfg_y_base <= $urandom; vif.cfg_acc_base <= $urandom; vif.cfg_col_mask <= $urandom;
    endtask

    task run_layer(tile_ctrl_item it);
      longint unsigned waited = 0;
      do @(negedge vif.clk); while (vif.busy !== 1'b0);
      vif.start <= 1;
      vif.cfg_m <= it.m; vif.cfg_kt <= it.kt; vif.cfg_nt <= it.nt;
      vif.cfg_x_base <= it.x_base; vif.cfg_w_base <= it.w_base; vif.cfg_b_base <= it.b_base;
      vif.cfg_y_base <= it.y_base; vif.cfg_acc_base <= it.acc_base; vif.cfg_col_mask <= it.mask;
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

    task drive_en();
      int unsigned stall = 0;
      bit          phase_bit = 0;
      forever begin
        @(negedge vif.clk);
        case (en_mode)
          EN_ALWAYS:    vif.en <= 1;
          EN_RANDOM:    vif.en <= ($urandom_range(0, 99) < pct_en);
          EN_ALTERNATE: begin phase_bit = !phase_bit; vif.en <= phase_bit; end
          EN_BURST: begin
            if (stall == 0 && $urandom_range(0, 99) < pct_burst) stall = $urandom_range(1, max_burst);
            vif.en <= (stall == 0);
            if (stall != 0) stall--;
          end
        endcase
      end
    endtask

    // Each feed tag with last=1 is one Y row; answer it with one y_row_done pulse later.
    task drive_y();
      longint unsigned cyc = 0;
      longint unsigned due[$];
      forever begin
        @(posedge vif.clk);
        cyc++;
        if (vif.feed_valid === 1'b1 && vif.en === 1'b1 && vif.feed_last === 1'b1)
          due.push_back(cyc + $urandom_range(1, max_y_lat));
        @(negedge vif.clk);
        vif.y_row_done <= (due.size() != 0 && due[0] <= cyc);
        if (due.size() != 0 && due[0] <= cyc) void'(due.pop_front());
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
        s.start = vif.start; s.busy = vif.busy; s.done = vif.done; s.en = vif.en;
        s.y_row_done = vif.y_row_done;
        s.cfg_m = vif.cfg_m; s.cfg_kt = vif.cfg_kt; s.cfg_nt = vif.cfg_nt;
        s.cfg_x_base = vif.cfg_x_base; s.cfg_w_base = vif.cfg_w_base; s.cfg_b_base = vif.cfg_b_base;
        s.cfg_y_base = vif.cfg_y_base; s.cfg_acc_base = vif.cfg_acc_base; s.cfg_col_mask = vif.cfg_col_mask;
        s.mul_en = vif.mul_en;
        s.w_rd_en = vif.w_rd_en; s.w_rd_addr = vif.w_rd_addr; s.w_load = vif.w_load; s.w_swap = vif.w_swap;
        s.x_rd_en = vif.x_rd_en; s.x_rd_addr = vif.x_rd_addr;
        s.feed_valid = vif.feed_valid; s.feed_first = vif.feed_first; s.feed_last = vif.feed_last;
        s.feed_acc_addr = vif.feed_acc_addr; s.feed_b_addr = vif.feed_b_addr; s.feed_y_addr = vif.feed_y_addr;
        ap.write(s);
      end
    endtask
  endclass

  // ------------------------------------------------------------------ reference model + scoreboard
  class tile_ctrl_scoreboard extends uvm_scoreboard;
    uvm_analysis_imp #(tile_ctrl_snap, tile_ctrl_scoreboard) imp;

    // current layer
    bit          active, empty_pending;
    int unsigned m, kt, nt, n_tiles, rows_exp;
    mask_t       mask;
    baddr_t      w_exp[$], x_exp[$];
    tag_t        tag_exp[$];          // per X read, in read order
    tag_t        tag_pending[$];      // read issued, tag not yet consumed
    int unsigned swaps, loads_since_swap, x_in_tile, y_rows;
    int unsigned en_since_x;          // en cycles since the last X read (inclusive of this cycle)
    bit          seen_x;              // at least one X read in this layer
    bit          prev_done;

    // totals
    int unsigned n_layers, n_tiles_all, n_w, n_x, n_tags, n_swaps, n_y, n_errors;
    int unsigned n_stall_reads;       // en low on the cycle right after an X read (the mid-stream case)
    int unsigned min_gap_seen = '1;
    bit          prev_x;
    `uvm_component_utils(tile_ctrl_scoreboard)
    function new(string name, uvm_component parent); super.new(name, parent); imp = new("imp", this); endfunction

    function void err(string msg, tile_ctrl_snap s);
      n_errors++;
      `uvm_error("SB", $sformatf("cycle %0d: %s", s.cycle, msg))
    endfunction

    // Build the expected read orders from the layout in the tile_ctrl header.
    function void start_layer(tile_ctrl_snap s);
      m = s.cfg_m; kt = s.cfg_kt; nt = s.cfg_nt; mask = s.cfg_col_mask;
      w_exp.delete(); x_exp.delete(); tag_exp.delete(); tag_pending.delete();
      swaps = 0; loads_since_swap = 0; x_in_tile = 0; y_rows = 0; seen_x = 0;
      if (m == 0 || kt == 0 || nt == 0) begin empty_pending = 1; return; end
      active = 1;
      n_tiles = kt * nt; rows_exp = m * nt;
      for (int unsigned n = 0; n < nt; n++)
        for (int unsigned k = 0; k < kt; k++) begin
          for (int r = ROWS - 1; r >= 0; r--)
            w_exp.push_back(baddr_t'(s.cfg_w_base + (n * kt + k) * ROWS + r));
          for (int unsigned i = 0; i < m; i++) begin
            tag_t t;
            x_exp.push_back(baddr_t'(s.cfg_x_base + i * kt + k));
            t.first = (k == 0); t.last = (k == kt - 1);
            t.acc = aaddr_t'(s.cfg_acc_base + i);
            t.b = baddr_t'(s.cfg_b_base + n);
            t.y = baddr_t'(s.cfg_y_base + i * nt + n);
            tag_exp.push_back(t);
          end
        end
    endfunction

    function void write(tile_ctrl_snap s);
      bit any_act = s.w_rd_en || s.w_load || s.w_swap || s.x_rd_en;
      if (!s.en && prev_x && active) n_stall_reads++;
      prev_x = s.x_rd_en;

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
        if (any_act) err("weight/X activity with no layer running", s);
        if (s.y_row_done) err("y_row_done with no layer running", s);   // env bug guard
        prev_done = s.done;
        return;
      end

      if (s.mul_en !== mask) err($sformatf("mul_en=%h, expected cfg_col_mask %h", s.mul_en, mask), s);
      if (!s.busy && !s.done) err("busy dropped before the layer finished", s);

      if (s.en) en_since_x++;

      // swap: exactly ROWS loads since the last swap, previous tile fully read and drained
      if (s.w_swap) begin
        n_swaps++;
        if (loads_since_swap != ROWS)
          err($sformatf("w_swap after %0d weight loads, expected %0d", loads_since_swap, ROWS), s);
        if (swaps > 0 && x_in_tile != m)
          err($sformatf("w_swap after only %0d of %0d X rows of the previous tile", x_in_tile, m), s);
        if (seen_x) begin
          if (en_since_x < min_gap_seen) min_gap_seen = en_since_x;
          if (en_since_x < MIN_GAP)
            err($sformatf("w_swap %0d en cycles after the last X read, need %0d (old tile still in the array)",
                          en_since_x, MIN_GAP), s);
        end
        swaps++; loads_since_swap = 0; x_in_tile = 0;
      end

      if (s.w_rd_en) begin
        n_w++;
        if (w_exp.size() == 0) err($sformatf("extra W read at %0d", s.w_rd_addr), s);
        else begin
          baddr_t e = w_exp.pop_front();
          if (s.w_rd_addr !== e) err($sformatf("W read addr %0d, expected %0d", s.w_rd_addr, e), s);
        end
      end
      if (s.w_load) loads_since_swap++;

      if (s.x_rd_en) begin
        n_x++;
        if (swaps == 0) err("X read before the first w_swap", s);
        if (x_in_tile >= m) err("X read past the end of the tile (no swap in between)", s);
        if (x_exp.size() == 0) err($sformatf("extra X read at %0d", s.x_rd_addr), s);
        else begin
          baddr_t e = x_exp.pop_front();
          tag_pending.push_back(tag_exp.pop_front());
          if (s.x_rd_addr !== e) err($sformatf("X read addr %0d, expected %0d", s.x_rd_addr, e), s);
        end
        x_in_tile++; en_since_x = 0; seen_x = 1;
      end

      // a tag is consumed on an en cycle; it belongs to the oldest read not yet consumed
      if (s.feed_valid && s.en) begin
        n_tags++;
        // the read on this same edge has not reached the tag register yet
        if (tag_pending.size() == (s.x_rd_en ? 1 : 0)) err("feed tag with no X read behind it", s);
        else begin
          tag_t e = tag_pending.pop_front();
          if (s.feed_first !== e.first || s.feed_last !== e.last || s.feed_acc_addr !== e.acc ||
              s.feed_b_addr !== e.b || s.feed_y_addr !== e.y)
            err($sformatf("tag first=%0b last=%0b acc=%0d b=%0d y=%0d, expected first=%0b last=%0b acc=%0d b=%0d y=%0d",
                          s.feed_first, s.feed_last, s.feed_acc_addr, s.feed_b_addr, s.feed_y_addr,
                          e.first, e.last, e.acc, e.b, e.y), s);
        end
      end

      if (s.y_row_done) begin n_y++; y_rows++; end

      // done: only after every Y row, every read and every tag
      if (s.done && !prev_done) begin
        if (y_rows != rows_exp) err($sformatf("done after %0d of %0d Y rows", y_rows, rows_exp), s);
        if (w_exp.size() || x_exp.size() || tag_pending.size())
          err($sformatf("done with %0d W reads, %0d X reads, %0d tags still expected",
                        w_exp.size(), x_exp.size(), tag_pending.size()), s);
        if (swaps != n_tiles) err($sformatf("done after %0d swaps, expected %0d", swaps, n_tiles), s);
        if (s.busy) err("done and busy both high", s);
        active = 0; n_layers++; n_tiles_all += n_tiles;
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
      cp_mask: coverpoint (it.mask == '1) { bins full = {1}; bins partial = {0}; }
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
    int unsigned  seed, n_sent, min_stall_reads;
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
      bit ok = (errs == 0) && (n_sent > 0) && (env.sb.n_layers == n_sent) && (env.sb.n_x > 0)
               && (env.sb.n_stall_reads >= min_stall_reads);
      $display("%s tile_ctrl.%s seed=%0d layers=%0d tiles=%0d w_reads=%0d x_reads=%0d tags=%0d swaps=%0d y_rows=%0d stalls_after_read=%0d min_swap_gap=%0d errors=%0d",
               ok ? "PASS" : "FAIL", get_type_name(), seed, env.sb.n_layers, env.sb.n_tiles_all,
               env.sb.n_w, env.sb.n_x, env.sb.n_tags, env.sb.n_swaps, env.sb.n_y,
               env.sb.n_stall_reads, env.sb.min_gap_seen, errs);
    endfunction
  endclass

  class tile_ctrl_directed_test extends tile_ctrl_base_test;
    `uvm_component_utils(tile_ctrl_directed_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    task run_seq();
      tile_ctrl_directed_seq seq = tile_ctrl_directed_seq::type_id::create("seq");
      env.drv.en_mode = EN_ALWAYS;      // first pass: no stalls, exact timing
      seq.start(env.sqr);
      n_sent = seq.n_layers;
      seq = tile_ctrl_directed_seq::type_id::create("seq2");
      env.drv.en_mode = EN_RANDOM;      // same shapes again with stalls
      env.drv.pct_en = 60;
      seq.start(env.sqr);
      n_sent += seq.n_layers;
      min_stall_reads = 1;
    endtask
  endclass

  class tile_ctrl_random_test extends tile_ctrl_base_test;
    `uvm_component_utils(tile_ctrl_random_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    virtual function void knobs();
      env.drv.en_mode = EN_RANDOM;
      env.drv.pct_en  = $urandom_range(40, 100);
    endfunction
    task run_seq();
      tile_ctrl_random_seq seq = tile_ctrl_random_seq::type_id::create("seq");
      knobs();
      seq.start(env.sqr);
      n_sent = seq.n_layers;
    endtask
  endclass

  // Targeted mid-stream stalls: alternate en every cycle, then long stall bursts.
  // An X read issued during a stall shows up as a duplicate read / missing tag here.
  class tile_ctrl_stall_test extends tile_ctrl_base_test;
    `uvm_component_utils(tile_ctrl_stall_test)
    function new(string name, uvm_component parent); super.new(name, parent); endfunction
    task run_seq();
      tile_ctrl_random_seq seq = tile_ctrl_random_seq::type_id::create("seq");
      seq.n = 10; seq.max_m = 20; seq.max_t = 3;
      env.drv.en_mode = EN_ALTERNATE;
      seq.start(env.sqr);
      n_sent = seq.n_layers;
      seq = tile_ctrl_random_seq::type_id::create("seq2");
      seq.n = 10; seq.max_m = 20; seq.max_t = 3;
      env.drv.en_mode = EN_BURST; env.drv.pct_burst = 25; env.drv.max_burst = 12;
      seq.start(env.sqr);
      n_sent += seq.n_layers;
      min_stall_reads = 20;
    endtask
  endclass

endpackage : tile_ctrl_pkg
