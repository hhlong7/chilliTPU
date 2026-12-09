// axil_regs_sva.sv - AXI4-Lite slave rules and register-bus rules for axil_regs, bound in tb_top.

module axil_regs_sva #(parameter int ADDR_W = 12, parameter int DATA_W = 32) (
  input logic clk, rst_n,
  input logic awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready,
  input logic [1:0] bresp, rresp,
  input logic [DATA_W-1:0] rdata,
  input logic wr_en, wr_ack, rd_en, rd_ack,
  input logic [ADDR_W-1:0] wr_addr, rd_addr,
  input logic [DATA_W-1:0] wr_data
);
  default clocking cb @(posedge clk); endclocking
  default disable iff (!rst_n);

  // A response stays up, unchanged, until the master takes it.
  a_b_hold:  assert property (bvalid && !bready |=> bvalid);
  a_r_hold:  assert property (rvalid && !rready |=> rvalid && $stable(rdata));
  a_okay:    assert property ((bvalid |-> bresp == 2'b00) and (rvalid |-> rresp == 2'b00));
  // The register bus request stays up, unchanged, until it is acknowledged.
  a_wr_hold: assert property (wr_en && !wr_ack |=> wr_en && $stable(wr_addr) && $stable(wr_data));
  a_rd_hold: assert property (rd_en && !rd_ack |=> rd_en && $stable(rd_addr));
  // A write response never comes while the decoder still holds the write.
  a_b_after_ack: assert property (wr_en |-> !bvalid);
  // No new address is accepted while its response is still pending.
  a_one_read: assert property (rvalid |-> !arready);
endmodule : axil_regs_sva
