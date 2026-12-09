// smoke_blink.sv - M3 smoke test: LED driver for the Zybo's four user LEDs.
//
// LD0 blinks (about 1 Hz) from the 125 MHz board clock, which runs as soon as the
// bitstream is loaded, even before the Arm core has started. So a blinking LD0 proves
// the bitstream and the pin constraints, with no software involved.
//
// Once the Arm app writes the LED register with bit [4] = 1, LD3..LD0 show led_reg[3:0].
//
// led_reg comes from smoke_regs on the PS clock. It feeds the pins through a mux only,
// never a flop on sysclk, so the two clocks don't need a synchronizer here.
//
// The counter has no reset: there is no reset on this clock. Its "= '0" is the
// FPGA power-up value, which Vivado supports (FPGA-only file, not in rtl/).

module smoke_blink (
  input  logic sysclk, // 125 MHz board clock (pin K17)
  input  logic [4:0] led_reg, // from smoke_regs: [4] = manual mode, [3:0] = LD3..LD0
  output logic [3:0] led  // LD3..LD0
);

  logic [26:0] count = '0; // bit 26 toggles every 2^26 / 125 MHz = 0.54 s

  always_ff @(posedge sysclk) count <= count + 1'b1;

  assign led = led_reg[4] ? led_reg[3:0] : {3'b000, count[26]};

endmodule : smoke_blink