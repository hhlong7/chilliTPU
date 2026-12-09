// smoke_regs.sv - M3 week-1 board smoke test: a tiny AXI-Lite slave the Arm core reads and writes.
//
//   offset  name     access  meaning
//   0x00    ID       ro      0x534D4B31 ("SMK1"): a read that returns this reached the PL
//   0x04    SCRATCH  rw      any value: write it, read the same value back
//   0x08    LED      rw      [4] = 1: LD3..LD0 = [3:0].  [4] = 0 (after reset): LD0 blinks
//   0x0C    INPUTS   ro      [3:0] = SW3..SW0, [7:4] = BTN3..BTN0 (synchronized)
//   anything else reads 0 and ignores writes; every response is OKAY (an error response would
//   crash a bare-metal app with a data abort, same rule as docs/regmap.md)
//
// Same bus rules as axil_regs (docs/regmap.md): aligned 32-bit accesses only, a write with any
// WSTRB bit low is ignored, rw registers reset to 0.
//
// Handshake: one write and one read can be in flight at a time. A write waits until AW and W are
// both valid, takes them together (awready = wready for one clock), and answers on B. A read
// takes AR, answers on R the next clock. All outputs are registered.
//
// Rules: synthesizable only, no initial blocks or delays, synchronous active-low reset.

module smoke_regs #(
  parameter int ADDR_W = 12,              // 4 KB window; only [3:2] select a register
  parameter logic [31:0] ID = 32'h534D_4B31    // "SMK1"
) (
  input  logic clk,
  input  logic rst_n,

  // AXI-Lite slave
  input  logic [ADDR_W-1:0] s_axi_awaddr,
  input  logic s_axi_awvalid,
  output logic s_axi_awready,
  input  logic [31:0] s_axi_wdata,
  input  logic [3:0] s_axi_wstrb,
  input  logic s_axi_wvalid,
  output logic s_axi_wready,
  output logic [1:0] s_axi_bresp,
  output logic s_axi_bvalid,
  input  logic s_axi_bready,
  input  logic [ADDR_W-1:0] s_axi_araddr,
  input  logic s_axi_arvalid,
  output logic s_axi_arready,
  output logic [31:0] s_axi_rdata,
  output logic [1:0] s_axi_rresp,
  output logic s_axi_rvalid,
  input  logic s_axi_rready,

  // board
  input  logic [3:0] sw,          // raw pins, synchronized here
  input  logic [3:0] btn,
  output logic [4:0] led_reg      // LED register: [4] = manual mode, [3:0] = LD3..LD0
);

  localparam int IDX_ID = 0, IDX_SCRATCH = 1, IDX_LED = 2, IDX_INPUTS = 3;

  logic [31:0] scratch;
  logic [7:0] in_meta, in_sync;           // 2-flop synchronizer for the switches and buttons

  // an address is a register only if every bit above [3:2] is 0 (no aliasing in the 4 KB window)
  function automatic int reg_index(input logic [ADDR_W-1:0] addr);
    if (addr[ADDR_W-1:4] != '0) return -1;
    return int'(addr[3:2]);
  endfunction

  // ------------------------------------------------------------------ write channel
  logic wr_go;
  assign wr_go = s_axi_awvalid && s_axi_wvalid && !s_axi_awready && !s_axi_bvalid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s_axi_awready <= 1'b0;
      s_axi_wready  <= 1'b0;
      s_axi_bvalid  <= 1'b0;
      scratch       <= '0;
      led_reg       <= '0;
    end else begin
      s_axi_awready <= wr_go; // one-clock ready pulse for both AW and W
      s_axi_wready  <= wr_go;
      if (s_axi_awready) begin // handshake on this edge: valid is still high
        if (s_axi_wstrb == 4'hF) begin
          case (reg_index(s_axi_awaddr))
            IDX_SCRATCH: scratch <= s_axi_wdata;
            IDX_LED:     led_reg <= s_axi_wdata[4:0];
            default:     ; // ro or unmapped: ignored
          endcase
        end
        s_axi_bvalid <= 1'b1;
      end else if (s_axi_bvalid && s_axi_bready) begin
        s_axi_bvalid <= 1'b0;
      end
    end
  end
  assign s_axi_bresp = 2'b00;              // OKAY

  // ------------------------------------------------------------------ read channel
  logic rd_go;
  assign rd_go = s_axi_arvalid && !s_axi_arready && !s_axi_rvalid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s_axi_arready <= 1'b0;
      s_axi_rvalid <= 1'b0;
      s_axi_rdata <= '0;
      in_meta <= '0;
      in_sync <= '0;
    end else begin
      in_meta <= {btn, sw};
      in_sync <= in_meta;
      s_axi_arready <= rd_go;
      if (s_axi_arready) begin // handshake on this edge: load the answer
        case (reg_index(s_axi_araddr))
          IDX_ID: s_axi_rdata <= ID;
          IDX_SCRATCH: s_axi_rdata <= scratch;
          IDX_LED: s_axi_rdata <= {27'd0, led_reg};
          IDX_INPUTS:  s_axi_rdata <= {24'd0, in_sync};
          default: s_axi_rdata <= '0;
        endcase
        s_axi_rvalid <= 1'b1;
      end else if (s_axi_rvalid && s_axi_rready) begin
        s_axi_rvalid <= 1'b0;
      end
    end
  end
  assign s_axi_rresp = 2'b00;// OKAY

endmodule : smoke_regs