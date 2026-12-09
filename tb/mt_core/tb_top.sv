// tb_top.sv - top of the mt_core testbench: clock, DUT, interface, M4 assertions, run_test().

`include "uvm_macros.svh"

module tb_top;
  timeunit 1ns;
  timeprecision 1ps;

  import uvm_pkg::*;
  import mt_core_pkg::*;
  import mt_core_geom_pkg::*;

  logic clk = 0;
  always #5 clk = ~clk;
  mt_core_if vif(clk);

  mt_core #(
    .MEM_DEPTH(MEM_DEPTH), .ACC_DEPTH(ACC_DEPTH), .BIAS_DEPTH(BIAS_DEPTH), .DIM_W(DIM_W), .WORK_W(WORK_W)
  ) dut (
    .clk, .rst_n(vif.rst_n),
    .x_wr_en(vif.x_wr_en), .x_wr_addr(vif.x_wr_addr), .x_wr_data(vif.x_wr_data),
    .w_wr_en(vif.w_wr_en), .w_wr_addr(vif.w_wr_addr), .w_wr_data(vif.w_wr_data),
    .bias_wr_en(vif.bias_wr_en), .bias_wr_addr(vif.bias_wr_addr), .bias_wr_data(vif.bias_wr_data),
    .y_wr_en(vif.y_wr_en), .y_wr_addr(vif.y_wr_addr), .y_wr_data(vif.y_wr_data),
    .y_rd_en(vif.y_rd_en), .y_rd_addr(vif.y_rd_addr), .y_rd_valid(vif.y_rd_valid), .y_rd_data(vif.y_rd_data),
    .q_push(vif.q_push), .q_ready(vif.q_ready), .q_m(vif.q_m), .q_kt(vif.q_kt), .q_nt(vif.q_nt),
    .q_n(vif.q_n), .q_x_base(vif.q_x_base), .q_w_base(vif.q_w_base), .q_b_base(vif.q_b_base),
    .q_y_base(vif.q_y_base), .q_scale(vif.q_scale), .q_shift(vif.q_shift), .q_relu(vif.q_relu),
    .q_work(vif.q_work),
    .mode(vif.mode), .active(vif.active), .overlap_en(vif.overlap_en), .max_slices(vif.max_slices),
    .hold(vif.hold), .busy(vif.busy), .layers_done(vif.layers_done),
    .count_a(vif.count_a), .count_b(vif.count_b), .ovf_clr(vif.ovf_clr), .ovf(vif.ovf)
  );

  // ---------------------------------------------------------------- observation for the test
  for (genvar t = 0; t < 2; t++) begin : g_obs
    assign vif.feeding[t]      = dut.feeding[t];
    assign vif.swap_overlap[t] = dut.w_swap_t[t] && dut.g_tenant[t].u_ctrl.fp_valid &&
                                 dut.g_tenant[t].u_ctrl.cnt <
                                 dut.g_tenant[t].u_ctrl.fp_drain;
    assign vif.regrant[t]      = dut.grant_valid[t] && dut.grant_count[t] != '0 && !dut.grant_keep[t];
  end

  // ---------------------------------------------------------------- M4 assertions (docs/m4-design.md 6)
  // A slice never has two owners.
  a_no_overlap: assert property (@(posedge clk) disable iff (!vif.rst_n)
    32'(dut.count_a) + 32'(dut.count_b) <= 4);

  // Ownership changes only when the tenant has nothing in flight.
  for (genvar t = 0; t < 2; t++) begin : g_sva_t
    a_rel_drained: assert property (@(posedge clk) disable iff (!vif.rst_n)
      dut.rel[t] |-> dut.g_tenant[t].u_ctrl.pipe_idle);
    // A tenant's controls are not active while it owns no slices.
    a_no_ctl_without_slices: assert property (@(posedge clk) disable iff (!vif.rst_n)
      (dut.held[t] == '0) |-> !(dut.w_load_t[t] || dut.w_swap_t[t] || dut.feed_valid[t]));
  end

  for (genvar s = 0; s < 4; s++) begin : g_sva_s
    // A slice's accumulator only takes rows of its owner, and Y rows go out while it still owns it.
    a_y_owner: assert property (@(posedge clk) disable iff (!vif.rst_n)
      dut.sl_y_en[s] |-> (dut.sl_y_tenant[s] ? dut.own_b[s] : dut.own_a[s]));
    a_en_owner: assert property (@(posedge clk) disable iff (!vif.rst_n)
      (dut.en[s] || dut.w_load[s] || dut.w_swap[s]) |-> (dut.own_a[s] || dut.own_b[s]));
  end

  // Mode 1 (paper-style): only one X stream at a time.
  a_one_stream: assert property (@(posedge clk) disable iff (!vif.rst_n)
    (vif.mode == 2'd1) |-> !(dut.feeding[0] && dut.feeding[1]));

  // +MTDEBUG=<n>: print tenant A's controller state for the first n cycles with a layer queued
  int dbg_n = 0, dbg_i = 0;
  initial void'($value$plusargs("MTDEBUG=%d", dbg_n));
  always @(posedge clk) if (dbg_n != 0 && dbg_i < dbg_n && (dut.busy[0] || dut.busy[1])) begin
    dbg_i++;
    $display("DBG t=%0t A seq=%0d ld=%0d fd=%0d held=%0d req=%0d gv=%0d gk=%0d gc=%0d rel=%0d sidb=%b adv=%0d swap=%0d wl=%0d rows=%0d cnt=%0d tap=%b yev=%b",
      $time, dut.g_tenant[0].u_ctrl.seq, dut.g_tenant[0].u_ctrl.ld, dut.g_tenant[0].u_ctrl.fd,
      dut.held[0], dut.req[0], dut.grant_valid[0], dut.grant_keep[0], dut.grant_count[0], dut.rel[0],
      dut.g_tenant[0].u_ctrl.sid_busy, dut.adv[0], dut.w_swap_t[0], dut.w_load_t[0],
      dut.g_tenant[0].u_ctrl.rows_fed, dut.g_tenant[0].u_ctrl.cnt, dut.tap_valid[0], dut.y_ev[0]);
  end

  initial begin
    uvm_config_db#(virtual mt_core_if)::set(null, "uvm_test_top*", "vif", vif);
    run_test();
  end
endmodule : tb_top
