// axil_regs.sv - AXI4-Lite slave that turns bus transactions into a simple register bus.
//
// It knows nothing about the register map: mt_top decodes the addresses (docs/regmap.md).
//
// Register bus (one write and one read can be pending at the same time):
//   wr_en, wr_addr, wr_data  held until the decoder answers with wr_ack (same cycle is fine).
//                            The write response (B) goes out only after wr_ack, so a later read
//                            sees the write (docs/regmap.md, "A read that starts after ...").
//   rd_en, rd_addr           held until rd_ack; rd_data is taken in the cycle of rd_ack.
//
// AXI rules kept here:
//   - AW and W are accepted independently, in either order; one write and one read in flight.
//   - A write with any WSTRB bit low is not passed on (no wr_en) and answers OKAY.
//   - Every response is OKAY: an error response would crash the bare-metal app with a data abort.
//   - Addresses are byte addresses, passed through unchanged; the decoder ignores unaligned ones.
//
// Rules: synthesizable only, no initial blocks or delays, synchronous active-low reset.

module axil_regs
#(
  parameter int ADDR_W = 12,
  parameter int DATA_W = 32
) (
  input  logic                clk,
  input  logic                rst_n,

  // AXI4-Lite slave
  input  logic [ADDR_W-1:0]   s_axi_awaddr,
  input  logic                s_axi_awvalid,
  output logic                s_axi_awready,
  input  logic [DATA_W-1:0]   s_axi_wdata,
  input  logic [DATA_W/8-1:0] s_axi_wstrb,
  input  logic                s_axi_wvalid,
  output logic                s_axi_wready,
  output logic [1:0]          s_axi_bresp,
  output logic                s_axi_bvalid,
  input  logic                s_axi_bready,
  input  logic [ADDR_W-1:0]   s_axi_araddr,
  input  logic                s_axi_arvalid,
  output logic                s_axi_arready,
  output logic [DATA_W-1:0]   s_axi_rdata,
  output logic [1:0]          s_axi_rresp,
  output logic                s_axi_rvalid,
  input  logic                s_axi_rready,

  // register bus
  output logic                wr_en,
  output logic [ADDR_W-1:0]   wr_addr,
  output logic [DATA_W-1:0]   wr_data,
  input  logic                wr_ack,
  output logic                rd_en,
  output logic [ADDR_W-1:0]   rd_addr,
  input  logic [DATA_W-1:0]   rd_data,
  input  logic                rd_ack
);

  // ---------------------------------------------------------------- write path
  logic                aw_full, w_full;
  logic [DATA_W/8-1:0] w_strb;
  logic                w_go;        // both halves of a write are here, response slot free

  assign s_axi_awready = !aw_full;
  assign s_axi_wready  = !w_full;
  assign w_go          = aw_full && w_full && !s_axi_bvalid;
  assign wr_en         = w_go && (&w_strb);
  assign s_axi_bresp   = 2'b00;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      aw_full      <= 1'b0;
      w_full       <= 1'b0;
      s_axi_bvalid <= 1'b0;
      wr_addr      <= '0;
      wr_data      <= '0;
      w_strb       <= '0;
    end else begin
      if (s_axi_awvalid && s_axi_awready) begin
        aw_full <= 1'b1;
        wr_addr <= s_axi_awaddr;
      end
      if (s_axi_wvalid && s_axi_wready) begin
        w_full <= 1'b1;
        wr_data <= s_axi_wdata;
        w_strb  <= s_axi_wstrb;
      end
      // a partial write is dropped without asking the decoder
      if (w_go && (wr_ack || !(&w_strb))) begin
        aw_full      <= 1'b0;
        w_full       <= 1'b0;
        s_axi_bvalid <= 1'b1;
      end else if (s_axi_bvalid && s_axi_bready) begin
        s_axi_bvalid <= 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------- read path
  logic ar_full;

  assign s_axi_arready = !ar_full && !s_axi_rvalid;
  assign rd_en         = ar_full;
  assign s_axi_rresp   = 2'b00;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ar_full      <= 1'b0;
      rd_addr      <= '0;
      s_axi_rvalid <= 1'b0;
      s_axi_rdata  <= '0;
    end else begin
      if (s_axi_arvalid && s_axi_arready) begin
        ar_full <= 1'b1;
        rd_addr <= s_axi_araddr;
      end
      if (ar_full && rd_ack) begin
        ar_full      <= 1'b0;
        s_axi_rvalid <= 1'b1;
        s_axi_rdata  <= rd_data;
      end else if (s_axi_rvalid && s_axi_rready) begin
        s_axi_rvalid <= 1'b0;
      end
    end
  end

endmodule : axil_regs
