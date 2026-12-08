
//FPGA reading interface for Zybo Z7 DDR3 RAM 
interface axi_ddr_read_if #(
  parameter int DATA_W = 64,
  parameter int ID_W   = 6
) (
  input logic clk,
  input logic rst_n
);
  // Read address channel. A request is accepted on arvalid && arready.
  logic [ID_W-1:0] arid;
  logic [31:0]     araddr;   // Physical byte address in PS DDR
  logic [3:0]      arlen;    // Beats per burst minus one
  logic [2:0]      arsize;   // log2(bytes per beat)
  logic [1:0]      arburst;  // 2'b01 for incrementing addresses
  logic [1:0]      arlock;
  logic [3:0]      arcache;
  logic [2:0]      arprot;
  logic [3:0]      arqos;
  logic            arvalid;
  logic            arready;

  // Read data channel. Each beat transfers on rvalid && rready.
  logic [ID_W-1:0]   rid;
  logic [DATA_W-1:0] rdata;
  logic [1:0]        rresp;
  logic              rlast;  // Final beat of this burst
  logic              rvalid;
  logic              rready;

//Defining master/slave interactions and directions
  modport master (
    input  clk, rst_n,
    output arid, araddr, arlen, arsize, arburst, arlock, arcache, arprot, arqos, arvalid,
    input  arready,
    input  rid, rdata, rresp, rlast, rvalid,
    output rready
  );

  modport slave (
    input  clk, rst_n,
    input  arid, araddr, arlen, arsize, arburst, arlock, arcache, arprot, arqos, arvalid,
    output arready,
    output rid, rdata, rresp, rlast, rvalid,
    input  rready
  );
endinterface : axi_ddr_read_if
