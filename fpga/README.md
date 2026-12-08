# FPGA

Everything here runs on the **Vivado PC** (Vivado 2026.1), in batch mode, from the repo root:

` ` `bash
vivado -mode batch -source fpga/build.tcl
` ` `

On Windows, `vivado` is `C:\AMDDesignTools\2026.1\Vivado\bin\vivado.bat` unless Vivado is on your PATH.
A build takes about 5–10 minutes and stops with an error if anything fails or timing is not met.
Keep the clone path short (like `C:\Users\you\chilliTPU`): Vivado's generated files hit Windows'
260-character path limit from a deep folder.

Outputs go to `fpga/build/smoke/` (gitignored): `smoke.bit`, `smoke.xsa` (for Vitis), `reports/`,
`build_info.txt` (git commit, timing), and the Vivado project `vivado/smoke.xpr` to open in the GUI.
Reports that go in the write-up are copied to `results/` with the git commit hash they were built from.

**One-time setup:** install the Zybo Z7-20 board files, from the Vivado Tcl console:

` ` `tcl
xhub::refresh_catalog [xhub::get_xstores xilinx_board_store]
xhub::install [xhub::get_xitems digilentinc.com:xilinx_board_store:zybo-z7-20:1.2]
` ` `

## Week 1 smoke test (M3)

LED blink plus AXI-Lite registers the Arm core can read and write.

| File | What it does |
|---|---|
| `smoke/smoke_regs.sv` | AXI-Lite slave at `0x4000_0000`: ID `0x534D4B31` (ro), SCRATCH (rw), LED (rw), INPUTS (ro) |
| `smoke/smoke_blink.sv` | LD0 blinks from the 125 MHz board clock until the Arm app sets LED bit 4 |
| `constraints/zybo_z7_20.xdc` | Pins for the board clock, LEDs, switches, buttons |

On the board: program `smoke.bit` from the Vivado Hardware Manager and LD0 blinks about once a
second (no software needed). The Vitis app that reads and writes the registers is in `fw/` (to do).