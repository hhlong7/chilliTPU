// axil_regs.sv - AXI-Lite slave: layer queue, start/done, cycle counters. Register map generated from spec/regmap.yaml.
//
// Status: SKELETON. Ports and behavior are TBD (see PROJECT_PLAN.md sections 4-5).
// Rules: synthesizable only, no initial blocks or delays, explicit reset,
// registered outputs on module boundaries, valid/ready on data ports.
// Parameter defaults come from dnn_pkg (referenced as dnn_pkg::NAME, not imported,
// so module parameters do not shadow package names).

module axil_regs
#(
  parameter int ADDR_W = 12,
  parameter int DATA_W = 32
) (
  input  logic clk,
  input  logic rst_n
  axi_ddr_read_if reg_in_if
  axil_regs_if reg_out_if
  output logic [12:0] reg_ddr3
  axi_ddr_read_if reg_out_if
);

 logic [143:0] reg_in [DATA_W-1:-]; // 144 bits of registers, 32 words (DATA_W=32) wide
 logic [143:0] reg_out [DATA_W-1:-]; // 144 bits of registers, 32 words (DATA_W=32) wide 
 logic [143:0] weight_reg [DATA_W-1:-]; // 144 bits of registers, 32 words (DATA_W=32) wide

 






endmodule : axil_regs
