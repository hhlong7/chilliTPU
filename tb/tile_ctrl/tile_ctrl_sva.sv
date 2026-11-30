// tile_ctrl_sva.sv - assertions for tile_ctrl, bound to the DUT in tb_top.sv.
// Bound with .*, so it also sees the DUT internal drain_cnt by name (used by covers only).
// Ordering and address checks live in the scoreboard; these are the cycle-level rules.

module tile_ctrl_sva #(
  parameter int COLS = 12, parameter int BUF_AW = 12, parameter int ACC_AW = 10, parameter int DRAIN_W = 5
) (
  input logic              clk,
  input logic              rst_n,
  input logic              start,
  input logic              busy,
  input logic              done,
  input logic              en,
  input logic              w_rd_en,
  input logic              w_load,
  input logic              w_swap,
  input logic              x_rd_en,
  input logic              feed_valid,
  input logic              feed_first,
  input logic              feed_last,
  input logic [ACC_AW-1:0] feed_acc_addr,
  input logic [BUF_AW-1:0] feed_b_addr,
  input logic [BUF_AW-1:0] feed_y_addr,
  // DUT internal
  input logic [DRAIN_W-1:0] drain_cnt
);
  default clocking cb @(posedge clk); endclocking
  default disable iff (!rst_n);

  // No X read during a stall: the BRAM would overwrite the word skew_buf has not taken yet.
  a_xrd_needs_en:   assert property (x_rd_en |-> en);
  // w_load is the W read delayed by the BRAM's one-cycle latency.
  a_wload_follows:  assert property (w_rd_en |=> w_load);
  a_wload_only:     assert property (!w_rd_en |=> !w_load);
  // Swap never lands on a cycle that is still shifting a weight in (pe.sv would take the OLD shadow).
  a_swap_no_load:   assert property (w_swap |-> !w_load);
  a_swap_pulse:     assert property (w_swap |=> !w_swap);
  // Buffer reads only while a layer runs.
  a_read_busy:      assert property ((w_rd_en || x_rd_en || w_swap) |-> busy);
  a_busy_done:      assert property (!(busy && done));
  // The tag only moves on en (it travels with the X word, which also holds during a stall).
  a_tag_hold:       assert property (!en |=> $stable({feed_valid, feed_first, feed_last,
                                                      feed_acc_addr, feed_b_addr, feed_y_addr}));

  c_stall_stream:   cover property (busy && !en && $past(x_rd_en));          // stall right after a read
  c_load_in_drain:  cover property (w_rd_en && drain_cnt != '0);             // next weights load while the array drains
  c_swap:           cover property (w_swap);
  c_start_busy:     cover property (start && busy);                          // start ignored mid-layer
  c_done:           cover property ($rose(done));
endmodule : tile_ctrl_sva
