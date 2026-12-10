# Board runbook: from the Mac to the M3 and M4 gates

One pass through everything that needs Vivado, Vitis and the Zybo Z7-20, with what each step
should print. **On Windows without a Mac, follow [`board-windows.md`](board-windows.md) instead**
(the commands that ran on the first board bring-up). Follow it top to bottom. **Bold** numbers are the ones the gates check.

Gates: **M3** = the `m2` bitstream prints PASS on the board with cycle counts.
**M4** = the `paper` and `ours` bitstreams print PASS. The board's CYCLES must equal the RTL
simulation exactly: CYCLES counts from `CTRL.START`, so the bus and the clock do not change it.

## 0. On the Mac, before going to the PC

```bash
git pull && make lint && make sim       # ends with "== SIM PASS"
make pc-bundle                          # ends with "pc-bundle: generated at commit <hash>"
```

`make pc-bundle` writes `build/pc_bundle.tar.gz` (about 1 MB): the generated register package
and header, the firmware's LeNet-5 vectors, and the JTAG fallback scripts (`fpga/jtag/`). Git
does not carry them. Copy it to the PC. The commit it prints must be the one you check out there.

## 1. PC setup (once)

1. `git fetch && git checkout <branch>` at the same commit as the bundle; then, at the repo root,
   `tar -xzf pc_bundle.tar.gz` (Windows 10+ has `tar`).
2. Zybo board files: see `fpga/README.md` (one `xhub::install` from the Vivado Tcl console).
3. Python for the UART logger: `pip install pyserial`.
4. Board: JP5 (boot mode) on **JTAG**, power jumper on USB (or the wall supply), one micro-USB
   cable on **PROG/UART**. Power switch on. That cable carries both JTAG and the UART.

## 2. Smoke test (Andrew, PR #27)

```text
vivado -mode batch -source fpga/build.tcl -tclargs smoke
```

Then the Vitis read/write of `ID` and `SCRATCH` (`fpga/README.md`, "Week 1 smoke test"). This
proves PS → AXI → PL before anything below depends on it.

## 3. Build the three bitstreams

```text
vivado -mode batch -source fpga/build.tcl -tclargs m2
vivado -mode batch -source fpga/build.tcl -tclargs paper
vivado -mode batch -source fpga/build.tcl -tclargs ours
```

Each ends with `build.tcl: PASS <design> commit=<hash> WNS=<ns> WHS=<ns>` and writes
`fpga/build/<design>/`: `<design>.bit`, `<design>.xsa`, `ps7_init.tcl`, `reports/`,
`build_info.txt`. Expect tens of minutes each. Yosys estimated about 17k LUTs for `m2` and 25k for
`paper`/`ours` (48% of the device), 94 BRAM36 and 174 DSPs (`results/m4.md`), so all three should
fit.

If timing fails (`timing NOT met`), rebuild at a slower FCLK, for example
`-tclargs ours 40`. CYCLES do not change; write the clock in the report.

## 4. First synthesis of `dnn_core` (M3 item) and the size sweep (M5)

From a bash (MSYS2 / Git Bash) terminal at the repo root:

```text
CLK_PERIOD_NS=8 bash scripts/synth.sh dnn_core                      # 12x12 at 125 MHz
CLK_PERIOD_NS=8 bash scripts/synth.sh dnn_core "ROWS=8 COLS=8"
CLK_PERIOD_NS=8 bash scripts/synth.sh dnn_core "ROWS=14 COLS=14"
```

Each prints `PASS synthesis dnn_core` and writes `build/synth/<tag>/`
(utilization and an unplaced timing estimate). All three sizes already pass the `dnn_core`
tests bit for bit in simulation (`make sim-size N=8`, `N=14`; `results/sweep.md`).

## 5. Build the app

```text
vitis -s fw/vitis/build_app.py m2
```

Prints the ELF path (`fw/vitis_ws/m2/...`). The script has not run on a real Vitis yet; if it
fails, use the GUI steps in `fw/README.md` (1b), or skip to step 8.

## 6. Run it and capture the UART

Terminal 1 (start it first; port: `fw/README.md`, step 2):

```text
python3 scripts/uart_log.py COM5 m2
```

Terminal 2:

```text
xsdb fw/vitis/run.tcl m2
```

Terminal 1 shows the lines below and exits with `uart_log.py: PASS`. Log:
`results/board/m2.log`. Then repeat steps 5 and 6 for `paper` and `ours`.

## 7. What the board must print

| Bitstream | RESULT design= | lenet_x2 cycles | lenet_x1 cycles |
|---|---|---:|---:|
| m2 | m2 | **42864** | **21432** |
| paper | paper | **30216** | **17131** |
| ours | ours-equal | **15662** | **11216** |
| ours | ours-dyn | **15662** | **11216** |
| ours | ours-seq | **22431** | **11216** |
| ours | ours-equal-noov | **27365** | **17131** |

Every RESULT line ends in `pass=1`, and the last line is `PASS board variant=<0|1|2> failures=0`.
The same lines come out of `make fw-sim VARIANT=<v>` on the Mac (`build/fw_sim_<v>/uart.log`).

## 8. If Vitis blocks steps 5-6: xsdb over JTAG

Needs only step 3 and the bundle. No UART, no ELF:

```text
xsdb fpga/jtag/m2.tcl            # about 2 min
xsdb fpga/jtag/paper.tcl         # about 3 min
xsdb fpga/jtag/ours.tcl          # about 5 min (ours_short.tcl: mode 2 only, about 3 min)
```

Same RESULT lines as step 7, then `PASS board variant=<v> failures=0 (jtag, <s> s)`. Log:
`results/board/<design>.log`. Each script replays the firmware's exact bus traffic and checks
every read against the simulation (`fw/README.md`, "Fallback").

## 9. Collect and commit

```text
vivado -mode batch -source scripts/vivado_reports.tcl -tclargs m2 paper ours
bash scripts/collect_results.sh
git add results/vivado results/board results/presynth
git commit -m "Board results: m2, paper, ours"
git push
```

`collect_results.sh` copies `fpga/build/<design>/reports` + `build_info.txt` into
`results/vivado/<design>/`, and `build/synth/<tag>/` into `results/vivado/synth_<tag>/`. Do not
commit `fpga/build/`, `build/` or `fw/vitis_ws/` (gitignored). Then, on the Mac:
`git pull && make report`. `results/report.md` puts board vs sim and Vivado vs Yosys side by side.

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `Zybo Z7-20 board files not found` | Install them once (`fpga/README.md`). |
| `rtl/pkg/dnn_regs_pkg.sv is missing` | The bundle was not unpacked at the repo root (step 1). |
| `timing NOT met` | Rebuild with a lower FCLK (step 3). Cycle counts do not change. |
| UART prints nothing | Wrong port, another program holds it, or the logger started after the run. Start the logger first, then `run.tcl`. |
| `FAIL register map version mismatch: INFO=0x00000000` or a hang | The PL is not answering at `0x4000_0000`: wrong bitstream, PS not initialized, or reset held. Rerun `run.tcl` (it programs and initializes everything). |
| CYCLES differ from step 7 but `pass=1` | A real difference between board and RTL. Do not rerun until it passes: keep the log, note the commit and the bitstream's `build_info.txt`, and compare with `make fw-sim` at the same commit. |
| `pass=0` or `MISMATCH` lines | Wrong Y values. Same as above; also check that the bundle matches the commit. |
| `vitis -s` fails | Use the GUI steps (`fw/README.md`, 1b) or the JTAG fallback (step 8). |
| `xsdb` cannot find `ps7_init.tcl` | The bitstream was built before this runbook's `build.tcl`; rebuild it (step 3). |
