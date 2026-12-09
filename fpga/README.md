# FPGA

Everything here runs on the **Vivado PC** (Vivado 2026.1), in batch mode, from the repo root:

```bash
vivado -mode batch -source fpga/build.tcl                       # smoke (default)
vivado -mode batch -source fpga/build.tcl -tclargs m2           # M4 bitstreams, see below
vivado -mode batch -source fpga/build.tcl -tclargs paper
vivado -mode batch -source fpga/build.tcl -tclargs ours
```

On Windows, `vivado` is `C:\AMDDesignTools\2026.1\Vivado\bin\vivado.bat` unless Vivado is on your PATH.
A build takes about 5–10 minutes and stops with an error if anything fails or timing is not met.
Keep the clone path short (like `C:\Users\you\chilliTPU`): Vivado's generated files hit Windows'
260-character path limit from a deep folder.

Outputs go to `fpga/build/<design>/` (gitignored), e.g. for smoke: `smoke.bit`, `smoke.xsa` (for Vitis), `reports/`,
`build_info.txt` (git commit, timing), and the Vivado project `vivado/smoke.xpr` to open in the GUI.
Reports that go in the write-up are copied to `results/` with the git commit hash they were built from.

**One-time setup:** install the Zybo Z7-20 board files, from the Vivado Tcl console:

```tcl
xhub::refresh_catalog [xhub::get_xstores xilinx_board_store]
xhub::install [xhub::get_xitems digilentinc.com:xilinx_board_store:zybo-z7-20:1.2]
```

## Week 1 smoke test (M3)

LED blink plus AXI-Lite registers the Arm core can read and write.

| File | What it does |
|---|---|
| `smoke/smoke_regs.sv` | AXI-Lite slave at `0x4000_0000`: ID `0x534D4B31` (ro), SCRATCH (rw), LED (rw), INPUTS (ro) |
| `smoke/smoke_blink.sv` | LD0 blinks from the 125 MHz board clock until the Arm app sets LED bit 4 |
| `constraints/zybo_z7_20.xdc` | Pins for the board clock, LEDs, switches, buttons |

On the board: program `smoke.bit` from the Vivado Hardware Manager and LD0 blinks about once a
second (no software needed). The Vitis app that reads and writes the registers is in `fw/` (to do).

## M4: three bitstreams of `mt_top`

One RTL source, three builds: `m2` (VARIANT 0, the M2 `dnn_core`), `paper` (VARIANT 1, the paper's
2 + 2 slices with one shared X feed) and `ours` (VARIANT 2, our partitioning; MODE register).
Each puts `mt_top` at `0x4000_0000` (4 KB, register map in `docs/regmap.md`) on M_AXI_GP0, FCLK0
50 MHz by default (a second argument sets it in MHz; cycle counts do not depend on it).

1. On the Mac or the PC: `python3 scripts/gen_regs.py` (makes `rtl/pkg/dnn_regs_pkg.sv` and
   `fw/src/dnn_regs.h`) and `python3 scripts/export_fw_vectors.py` (makes `fw/src/vectors_lenet.h`;
   needs `make vectors` first). All three are gitignored.
2. On the PC: the three builds above.
3. Vitis: one standalone app from `fw/src/` (see `fw/README.md`) on each XSA. Program the
   bitstream, run, and save the UART output to `results/board/<design>.log`.
4. `make report`: the board's CYCLES must equal the simulation exactly (`results/m4.md`).

`mt_top_wrap.v` is the plain-Verilog shell the block design instantiates.
