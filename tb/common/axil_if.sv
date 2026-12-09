// axil_if.sv - AXI4-Lite bus between a test (master) and a DUT slave, with master tasks.
//
// The tasks drive on the falling edge and look at READY/VALID on the falling edge too: a handshake
// seen there completes at the next rising edge. Random gaps before each
// VALID and random BREADY/RREADY delays come from `max_gap` (0 = back to back).
// Used by tb/axil_regs and tb/mt_top.

interface axil_if #(parameter int ADDR_W = 12, parameter int DATA_W = 32) (input logic clk);
  logic                  rst_n;
  // write address
  logic [ADDR_W-1:0]     awaddr = '0;  logic awvalid = 0, awready;
  // write data
  logic [DATA_W-1:0]     wdata = '0;   logic [DATA_W/8-1:0] wstrb = '0; logic wvalid = 0, wready;
  // write response
  logic [1:0]            bresp;   logic bvalid, bready = 0;
  // read address
  logic [ADDR_W-1:0]     araddr = '0;  logic arvalid = 0, arready;
  // read data
  logic [DATA_W-1:0]     rdata;   logic [1:0] rresp; logic rvalid, rready = 0;

  int max_gap = 0;              // largest random wait, in cycles, before each VALID / READY
  int writes = 0, reads = 0;    // completed transactions

  task automatic gap();
    repeat ($urandom_range(0, max_gap)) @(negedge clk);
  endtask

  // Sends AW and W in a random order (or together), then waits for B.
  task automatic write(input logic [ADDR_W-1:0] addr, input logic [DATA_W-1:0] data,
                       input logic [DATA_W/8-1:0] strb = '1);
    @(negedge clk);
    fork
      begin
        gap();
        awaddr = addr; awvalid = 1;
        while (awready !== 1'b1) @(negedge clk);   // ready seen at a falling edge: taken at the next rising edge
        @(negedge clk); awvalid = 0; awaddr = 'x;
      end
      begin
        gap();
        wdata = data; wstrb = strb; wvalid = 1;
        while (wready !== 1'b1) @(negedge clk);
        @(negedge clk); wvalid = 0; wdata = 'x;
      end
    join
    gap();
    bready = 1;
    while (bvalid !== 1'b1) @(negedge clk);
    if (bresp !== 2'b00) $error("axil_if: write to %h answered %b", addr, bresp);
    @(negedge clk); bready = 0;
    writes++;
  endtask

  task automatic read(input logic [ADDR_W-1:0] addr, output logic [DATA_W-1:0] data);
    @(negedge clk);
    gap();
    araddr = addr; arvalid = 1;
    while (arready !== 1'b1) @(negedge clk);
    @(negedge clk); arvalid = 0; araddr = 'x;
    gap();
    rready = 1;
    while (rvalid !== 1'b1) @(negedge clk);
    if (rresp !== 2'b00) $error("axil_if: read of %h answered %b", addr, rresp);
    data = rdata;
    @(negedge clk); rready = 0;
    reads++;
  endtask
endinterface : axil_if
