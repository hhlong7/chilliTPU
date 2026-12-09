// axil_regs_pkg.sv - test for axil_regs: random writes and reads through the AXI-Lite master
// against a register-file model behind the register bus (tb_top).
//
// Checks: every read returns the last full write to that word; a write with a WSTRB bit low
// changes nothing and still answers OKAY; reads and writes run at the same time; random VALID,
// READY and acknowledge delays (including back to back and same-cycle acknowledge).
// Assertions in axil_regs_sva.sv check the handshakes.
//
// Ends with exactly one line:  PASS axil_regs.<test> seed=<s> ...  or  FAIL ...

`include "uvm_macros.svh"

package axil_regs_pkg;
  timeunit 1ns;
  timeprecision 1ps;
  import uvm_pkg::*;

  class axil_regs_test extends uvm_test;
    virtual axil_if bus;
    int seed, checks, partial;
    logic [31:0] model [1024];
    `uvm_component_utils(axil_regs_test)

    function new(string name, uvm_component parent);
      super.new(name, parent);
    endfunction

    function void build_phase(uvm_phase phase);
      if (!uvm_config_db#(virtual axil_if)::get(this, "", "bus", bus)) `uvm_fatal("NOVIF", "no bus")
      void'($value$plusargs("SEED=%d", seed));
      foreach (model[i]) model[i] = 32'hDEAD_0000 | i;
    endfunction

    task check_read(int word);
      logic [31:0] got;
      bus.read(12'(word * 4), got);
      checks++;
      if (got !== model[word])
        `uvm_error("READ", $sformatf("word %0d: got %h expected %h", word, got, model[word]))
    endtask

    task run_phase(uvm_phase phase);
      phase.raise_objection(this);
      bus.rst_n = 0;
      repeat (3) @(negedge bus.clk);
      bus.rst_n = 1;
      for (int round = 0; round < 4; round++) begin
        bus.max_gap = round;                   // 0: back to back ... 3: slow master
        $root.tb_top.ack_gap = 3 - round;      // slow decoder when the master is fast
        // writes then reads of the same words
        for (int i = 0; i < 64; i++) begin
          int w = $urandom_range(0, 63);
          logic [31:0] d = $urandom;
          if ($urandom_range(0, 7) == 0) begin
            bus.write(12'(w * 4), d, 4'($urandom_range(0, 14)));   // partial: must change nothing
            partial++;
          end else begin
            bus.write(12'(w * 4), d);
            model[w] = d;
          end
          check_read(w);                       // a read after the response sees the write
        end
        // reads and writes at the same time, on different words
        fork
          for (int i = 0; i < 32; i++) begin
            int w = 64 + $urandom_range(0, 31);
            logic [31:0] d = $urandom;
            bus.write(12'(w * 4), d);
            model[w] = d;
          end
          for (int i = 0; i < 32; i++) check_read($urandom_range(0, 63));
        join
        for (int w = 64; w < 96; w++) check_read(w);
      end
      phase.drop_objection(this);
    endtask

    function void report_phase(uvm_phase phase);
      uvm_report_server server = uvm_report_server::get_server();
      int errors = server.get_severity_count(UVM_ERROR) + server.get_severity_count(UVM_FATAL);
      bit ok = errors == 0 && checks > 500 && partial > 0;
      $display("%s axil_regs.%s seed=%0d writes=%0d reads=%0d checks=%0d partial_writes=%0d decoder_writes=%0d errors=%0d",
               ok ? "PASS" : "FAIL", get_type_name(), seed, bus.writes, bus.reads, checks, partial,
               $root.tb_top.wr_count, errors);
    endfunction
  endclass
endpackage : axil_regs_pkg
