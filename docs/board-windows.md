# Run chilliTPU on the Zybo from Windows

Step by step, from a fresh clone to the RESULT lines on the board. Every command here ran on the
first board bring-up (Windows 11, Vivado + Vitis 2026.1, 2026-12-09). Use **Command Prompt**
(`cmd`), at the repo root, unless a step says otherwise. Background and the expected-output table:
[`board-runbook.md`](board-runbook.md).

Time: about 45 minutes the first time, most of it the bitstream build (about 10 minutes per design).

## What you need

- Digilent **Zybo Z7-20** and a micro-USB **data** cable (some cables only carry power).
- **Vivado and Vitis** 2026.1 with Zynq-7000 device support. The commands below assume the
  default install folder, `C:\AMDDesignTools\2026.1`; change `XIL` if yours is elsewhere.
- **Git for Windows** (includes Git Bash) and **Python 3** (the `py` launcher, python.org).

## 1. Get the code and the Python packages

```text
git clone https://github.com/hhlong7/chilliTPU.git
cd chilliTPU
py -m pip install numpy pyyaml pyserial matplotlib
```

If `git log` or `git diff` prints `'xterm-ghostty': unknown terminal type`, run
`set TERM=xterm-256color` in that window (or add `--no-pager` to the git command).

## 2. Generate the files that are not in git

The register package, the register header and the LeNet-5 test vectors for the firmware are
generated from `spec/regmap.yaml` and the trained weights in `sw/fixtures/lenet5/`:

```text
py scripts/gen_regs.py
py sw/py/vecgen.py --model-dir sw/fixtures/lenet5 --images sw/fixtures/lenet5/test_images.npz --n-images 1
py scripts/export_fw_vectors.py
```

Check: `dir rtl\pkg\dnn_regs_pkg.sv fw\src\dnn_regs.h fw\src\vectors_lenet.h` lists all three.
(These are the same files `make pc-bundle` packs on a Mac/Linux machine; either way works.)

## 3. Put the tools on the PATH (every new window)

```text
set XIL=C:\AMDDesignTools\2026.1
set PATH=%XIL%\Vitis\bin;%XIL%\Vivado\bin;%PATH%
```

Check: `where vivado vitis xsdb` prints three paths. A new Command Prompt window forgets this:
run the two lines again there.

## 4. One time only: Zybo board files

The first build stops with `Zybo Z7-20 board files not found` until Vivado has them:

```text
vivado -mode tcl
```

At the `Vivado%` prompt:

```text
xhub::refresh_catalog [xhub::get_xstores xilinx_board_store]
xhub::install [xhub::get_xitems digilentinc.com:xilinx_board_store:zybo-z7-20:1.2]
exit
```

## 5. Build the bitstream

Three designs come from one source: `m2` (one network at a time, the baseline), `paper` (the
paper's array partitioning), `ours` (our partitioning). Start with `ours`:

```text
vivado -mode batch -source fpga/build.tcl -tclargs ours
```

About 10 minutes. It ends with
`build.tcl: PASS ours commit=... WNS=... WHS=... -> ...\fpga\build\ours\ours.bit, ours.xsa`.
The four `CRITICAL WARNING: [PSU-1..4] ... negative DQS skew` lines come from Digilent's DDR
preset and are harmless. Run one Vivado build at a time.

## 6. Build the app

```text
vitis -s fw/vitis/build_app.py ours
```

Ends with `build_app.py: PASS ours -> ...\chilli_ours.elf`. It needs the `.xsa` from step 5, so
wait for that build's PASS line first. If Vitis leaves a `vitis` folder in the repo root, delete
it; do not commit it.

## 7. Connect the board

1. Jumper **JP5** on **JTAG**. Cable in the **PROG/UART** micro-USB port. Power switch on.
2. Find the UART port:

   ```text
   py -m serial.tools.list_ports -v
   ```

   The Zybo is the `USB Serial Port` with `VID:PID=0403:6010` (it was `COM3` on our PC). Only one
   COM port shows: the chip's other channel is the JTAG cable.
3. Close Vivado's Hardware Manager and any serial terminal (PuTTY, Vitis' terminal): they hold the
   JTAG cable or the COM port.

## 8. Run it

You need two Command Prompt windows at the repo root (step 3 in each). Neither opens Vivado or
Vitis; a build still running in a third window does not matter.

**Window 1, the UART logger, first** (use your COM number):

```text
py scripts/uart_log.py COM3 ours
```

**Window 2, program the board and start the app:**

```text
xsdb fw/vitis/run.tcl ours
```

Window 2 prints `run.tcl: ours running; results on the UART (scripts/uart_log.py)`. Window 1 gets
the results within a few seconds and saves them to `results\board\ours.log`:

```text
chilliTPU M4 board test
variant 2
RESULT design=ours-equal workload=lenet_x2 cycles=15662 cycles_a=15662 cycles_b=15662 pass=1
RESULT design=ours-equal workload=lenet_x1 cycles=11216 cycles_a=11216 cycles_b=0 pass=1
RESULT design=ours-dyn workload=lenet_x2 cycles=15662 cycles_a=15662 cycles_b=15662 pass=1
RESULT design=ours-dyn workload=lenet_x1 cycles=11216 cycles_a=11216 cycles_b=0 pass=1
RESULT design=ours-seq workload=lenet_x2 cycles=22431 cycles_a=11216 cycles_b=22431 pass=1
RESULT design=ours-seq workload=lenet_x1 cycles=11216 cycles_a=11216 cycles_b=0 pass=1
RESULT design=ours-equal-noov workload=lenet_x2 cycles=27365 cycles_a=27365 cycles_b=27365 pass=1
RESULT design=ours-equal-noov workload=lenet_x1 cycles=17131 cycles_a=17131 cycles_b=0 pass=1
PASS board variant=2 failures=0
uart_log.py: PASS, log in ...\results\board\ours.log
```

`pass=1` means every output of both LeNet-5 networks matched the golden model bit for bit;
`cycles` is the time for the run in clock cycles. Two networks: **15,662 cycles with our
partitioning** vs 30,216 for the paper's (1.93x) and 42,864 one after the other on `m2` (2.74x).

To compare, repeat steps 5, 6 and 8 with `paper` (30216 / 17131 cycles) and `m2` (42864 / 21432).
A board that is already built and set up only needs step 8 (run window 1 first, then window 2).

## 9. Collect the Vivado reports (area, timing, power)

Once the three bitstreams are built (step 5), write every report of both stages, synthesis and
implementation, into `results\vivado\<design>\{synth,impl}\`. It reopens the projects; no rebuild:

```text
vivado -mode batch -source scripts/vivado_reports.tcl -tclargs m2 paper ours
```

About 1-2 minutes per design; ends with `vivado_reports.tcl: PASS (m2, paper, ours)`. Per stage:
utilization (flat and per module), timing summary (WNS, TNS, WHS, THS, WPWS), the 10 worst paths,
logic-level distribution, control sets, high-fanout nets and power; implementation adds power per
module, congestion, clock utilization, route status, DRC and methodology. Commit `results/vivado`;
`make report` (Mac/Linux) turns them into tables and `results/vivado/summary.csv`.

## 10. See what the network computed

After the RESULT lines, the app prints every layer's output as read back from the chip
(`DUMP ...` and `Y ...` lines, about 2.5 s), and the logger saves them in the same log. Then:

```text
py scripts/show_layers.py --log results/board/ours.log
```

It compares each layer byte for byte with the golden model (`conv1: 3456 bytes, 0 differ (bit
exact)` ...), prints the network's answer, and draws a figure in `results\figures\`:

```text
fc3 scores: [-16, -9, 15, 13, -41, -41, -95, 78, -9, 11] -> predicted digit 7
```

The input is a 28x28 handwritten digit; the output is 10 scores, one per digit 0-9, and the
highest is the answer. The figure shows the input, the conv feature maps, and the scores. Without
`--log`, the script draws the expected outputs instead (no board needed).

## Optional: see how the core is wired (Vivado schematic)

```text
vivado -mode tcl
```

Paste at the `Vivado%` prompt (`mt_core` = the shared array; `mt_top` = the board top, then add
`-generic VARIANT=2` to the `synth_design` line):

```text
set top mt_core
create_project -in_memory -part xc7z020clg400-1
set fh [open tb/$top/files.f]; set f {}
foreach l [split [read $fh] "\n"] { set l [string trim [regsub {//.*} $l ""]]; if {[string match "rtl/*" $l]} { lappend f $l } }
close $fh
read_verilog -sv $f
synth_design -rtl -top $top -name rtl_1
start_gui
```

In the GUI: Window > Netlist, click the top line, press **F4**. Double-click a block to open it.

## Troubleshooting

| What you see | Fix |
|---|---|
| `'vivado'` / `'vitis'` / `'xsdb'` is not recognized | Step 3 in this window. |
| `Zybo Z7-20 board files not found` | Step 4, once. |
| `rtl/pkg/dnn_regs_pkg.sv is missing` | Step 2. |
| `python.exe - Bad Image ... python3.DLL ... 0xc0e90002` when running `vitis` | Windows 11 **Smart App Control** is blocking Vitis' Python (this is what happened on our PC; turning it off fixed it). Check with `Get-MpComputerStatus \| Select SmartAppControlState` in PowerShell (`On` or `Eval` = the cause). It has no per-app exception: the fix is Windows Security > App & browser control > Smart App Control > Off, and Windows may not let you turn it back on without a reset, so decide that yourself. To avoid it, skip Vitis: `xsdb fpga/jtag/ours.tcl` runs the same test without Python (needs `make jtag-tcl` on a Mac/Linux machine; `board-runbook.md` step 8). |
| `uart_log.py: cannot open COMx` | Wrong COM number (step 7.2), or another program has the port open. |
| Window 1 prints nothing | Start the logger first, then rerun window 2: every run starts from the beginning. |
| `build.tcl: ... timing NOT met` | Rebuild at a lower clock: `-tclargs ours 40`. Cycle counts do not change. |
| CYCLES differ from the numbers above, or `pass=0` | Keep the log and the commit (`git log -1`); do not rerun until it passes. Compare with `make fw-sim VARIANT=<0/1/2>` on a Mac/Linux machine. |
