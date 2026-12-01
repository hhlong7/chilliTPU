// tile_ctrl_sva.sv - assertions for tile_ctrl, bound to the DUT in tb_top.sv (with .*).
// Command order and addresses live in the scoreboard; these are the cycle-level handshake rules.

module tile_ctrl_sva #(
  parameter int COLS = 12, parameter int ADDR_W = 12, parameter int M_W = 11, parameter int N_W = 4
) (
  input logic                        clk,
  input logic                        rst_n,
  input logic                        start,
  input logic                        busy,
  input logic                        done,
  input logic                        cmd_valid,
  input logic                        cmd_ready,
  input logic [ADDR_W-1:0]           cmd_x_base,
  input logic [ADDR_W-1:0]           cmd_w_base,
  input logic [ADDR_W-1:0]           cmd_bias_addr,
  input logic [ADDR_W-1:0]           cmd_y_base,
  input logic [ADDR_W-1:0]           cmd_y_stride,
  input logic [M_W-1:0]              cmd_m,
  input logic [N_W-1:0]              cmd_n,
  input logic                        cmd_first_k,
  input logic                        cmd_last_k,
  input logic [dnn_pkg::SCALE_W-1:0] cmd_scale,
  input logic [dnn_pkg::SHIFT_W-1:0] cmd_shift,
  input logic                        cmd_relu,
  input logic                        dp_done
);
  default clocking cb @(posedge clk); endclocking
  default disable iff (!rst_n);

  // docs/datapath.md: hold cmd_valid and every field stable until a rising edge with cmd_ready.
  a_cmd_hold:     assert property (cmd_valid && !cmd_ready |=> cmd_valid);
  a_cmd_stable:   assert property (cmd_valid && !cmd_ready |=> $stable({cmd_x_base, cmd_w_base, cmd_bias_addr,
                                                     cmd_y_base, cmd_y_stride, cmd_m, cmd_n, cmd_first_k,
                                                     cmd_last_k, cmd_scale, cmd_shift, cmd_relu}));
  // One command at a time is checked in the scoreboard (it tracks the pass in flight).
  // Field ranges the datapath requires.
  a_cmd_m_range:  assert property (cmd_valid |-> cmd_m != '0);
  a_cmd_n_range:  assert property (cmd_valid |-> cmd_n != '0 && cmd_n <= N_W'(COLS));
  a_cmd_busy:     assert property (cmd_valid |-> busy);
  a_busy_done:    assert property (!(busy && done));

  c_hold:         cover property (cmd_valid && !cmd_ready);                 // datapath not ready yet
  c_handoff:      cover property (cmd_valid && cmd_ready);
  c_narrow_n:     cover property (cmd_valid && cmd_ready && cmd_n < N_W'(COLS));  // partial last N tile
  c_first_last:   cover property (cmd_valid && cmd_ready && cmd_first_k && cmd_last_k);  // KT = 1
  c_start_busy:   cover property (start && busy);                            // start ignored mid-layer
  c_done:         cover property ($rose(done));
endmodule : tile_ctrl_sva
