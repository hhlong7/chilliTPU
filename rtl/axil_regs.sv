// axil_regs.sv - AXI-Lite slave: layer queue, start/done, cycle counters. Register map generated from spec/regmap.yaml.
//
// Status: SKELETON. Ports and behavior are TBD. The contract is docs/regmap.md
// (AXI-Lite slave, 32-bit data, 12-bit address, buffer window via BUF_ADDR/BUF_DATA).
// Rules: synthesizable only, no initial blocks or delays, explicit reset,
// registered outputs on module boundaries, valid/ready on data ports.
// Parameter defaults come from dnn_pkg (referenced as dnn_pkg::NAME, not imported,
// so module parameters do not shadow package names).
//
// Draft from PR #26 (Carter), kept here so it compiles. Still to decide:
// - Ports: the draft used interface ports, but axil_regs_if lives in tb/ (RTL cannot
//   use it), reg_out_if was declared twice, and docs/regmap.md has no DDR master.
//   Draft port list, for reference:
//     axi_ddr_read_if reg_in_if, axil_regs_if reg_out_if,
//     output logic [12:0] reg_ddr3, axi_ddr_read_if reg_out_if
// - The arrays below: the draft range [DATA_W-1:-] was not legal; [DATA_W] keeps
//   its "32 entries of 144 bits" meaning.

module axil_regs
#(
  parameter int ADDR_W = 12,
  parameter int DATA_W = 32
) (
  input  logic clk,
  input  logic rst_n
);

  logic [143:0] reg_in     [DATA_W];   // 32 entries of 144 bits (draft)
  logic [143:0] reg_out    [DATA_W];
  logic [143:0] weight_reg [DATA_W];

  // Nothing drives or reads these yet: tie them to 0 until the register logic exists.
  assign reg_in     = '{default: '0};
  assign reg_out    = '{default: '0};
  assign weight_reg = '{default: '0};

  logic unused;
  assign unused = &{clk, rst_n, 1'(ADDR_W), reg_in[0], reg_out[0], weight_reg[0]};

endmodule : axil_regs
