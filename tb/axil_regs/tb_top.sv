// tb_top.sv - axil_regs testbench: clock, DUT, AXI-Lite master interface, a register-file model
// with random acknowledge delays, assertions, run_test().

`include "uvm_macros.svh"

module tb_top;
  timeunit 1ns;
  timeprecision 1ps;
  import uvm_pkg::*;
  import axil_regs_pkg::*;

  logic clk = 0;
  always #5 clk = ~clk;
  axil_if bus(clk);

  logic        wr_en, wr_ack, rd_en, rd_ack;
  logic [11:0] wr_addr, rd_addr;
  logic [31:0] wr_data, rd_data;

  axil_regs dut (
    .clk, .rst_n(bus.rst_n),
    .s_axi_awaddr(bus.awaddr), .s_axi_awvalid(bus.awvalid), .s_axi_awready(bus.awready),
    .s_axi_wdata(bus.wdata), .s_axi_wstrb(bus.wstrb), .s_axi_wvalid(bus.wvalid), .s_axi_wready(bus.wready),
    .s_axi_bresp(bus.bresp), .s_axi_bvalid(bus.bvalid), .s_axi_bready(bus.bready),
    .s_axi_araddr(bus.araddr), .s_axi_arvalid(bus.arvalid), .s_axi_arready(bus.arready),
    .s_axi_rdata(bus.rdata), .s_axi_rresp(bus.rresp), .s_axi_rvalid(bus.rvalid), .s_axi_rready(bus.rready),
    .wr_en, .wr_addr, .wr_data, .wr_ack, .rd_en, .rd_addr, .rd_data, .rd_ack
  );

  bind axil_regs axil_regs_sva sva (
    .clk, .rst_n,
    .awvalid(s_axi_awvalid), .awready(s_axi_awready), .wvalid(s_axi_wvalid), .wready(s_axi_wready),
    .bvalid(s_axi_bvalid), .bready(s_axi_bready), .arvalid(s_axi_arvalid), .arready(s_axi_arready),
    .rvalid(s_axi_rvalid), .rready(s_axi_rready), .bresp(s_axi_bresp), .rresp(s_axi_rresp),
    .rdata(s_axi_rdata), .wr_en, .wr_ack, .rd_en, .rd_ack, .wr_addr, .rd_addr, .wr_data
  );

  // ---------------------------------------------------------------- decoder model
  // 1024 words; the ack comes 0..ack_gap cycles after the request (0 = same cycle, combinational).
  logic [31:0] mem [1024];
  int ack_gap = 0, wr_wait = 0, rd_wait = 0, wr_count = 0;
  bit wr_ready_now, rd_ready_now;
  initial foreach (mem[i]) mem[i] = 32'hDEAD_0000 | i;
  assign wr_ack  = wr_en && wr_wait == 0;
  assign rd_ack  = rd_en && rd_wait == 0;
  assign rd_data = mem[rd_addr[11:2]];
  always @(posedge clk) begin
    if (wr_ack) begin
      mem[wr_addr[11:2]] <= wr_data;
      wr_count++;
    end
    if (!wr_en || wr_ack) wr_wait <= $urandom_range(0, ack_gap); else wr_wait <= wr_wait - 1;
    if (!rd_en || rd_ack) rd_wait <= $urandom_range(0, ack_gap); else rd_wait <= rd_wait - 1;
  end

  initial begin
    uvm_config_db#(virtual axil_if)::set(null, "uvm_test_top*", "bus", bus);
    run_test();
  end
endmodule : tb_top
