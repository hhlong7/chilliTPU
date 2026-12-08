# chilliTPU

Multi-tenant INT8 systolic array accelerator with a dynamic partition controller, on the Digilent Zybo Z7-20.
CPE 5350 final project.

- **Plan, schedule, and task list:** [PROJECT_PLAN.md](PROJECT_PLAN.md)
- **Datapath memory layout and controller interface:** [docs/datapath.md](docs/datapath.md)
- **Original brief:** [docs/PROJECT_BRIEF.md](docs/PROJECT_BRIEF.md)
- **Decisions and results:** [results/log.md](results/log.md)

## Quick start (Mac)

```bash
python3 -m pip install -r requirements.txt
make help
make sim TB=smoke      # UVM smoke test in Verilator
make lint              # lint all RTL
```

To lint only the PE and systolic array with Verilator (Bash on Mac/Linux or the
MSYS2 UCRT64 shell on Windows):

```bash
bash scripts/lint.sh                 # both modules; fails if either fails
bash scripts/lint.sh pe              # PE only
bash scripts/lint.sh systolic_array  # array, including its PE dependency
```

Terminal synthesis and directed simulation (Bash or MSYS2 UCRT64):

```bash
bash scripts/synth.sh                 # Vivado synthesis: PE and default 12x12 array
bash scripts/synth.sh pe              # PE only; or use systolic_array
bash scripts/run_tb.sh                # six direct-feed cases and two buffered-feed cases
bash scripts/run_tb.sh 12 12          # one array configuration
bash scripts/run_tb.sh 2 3 4 16       # ROWS COLS DATA_W PSUM_W
```

Synthesis requires Vivado; the script detects standard Windows installs or
accepts `VIVADO=/path/to/vivado`. Set `FPGA_PART` and `CLK_PERIOD_NS` to override
the Zybo Z7-20 part (`xc7z020clg400-1`) and 10 ns clock. Checkpoints, netlists,
and utilization/timing reports go to `build/synth/<top>/`. Timing reports are
unplaced synthesis estimates. Install Vivado's Zynq-7000 device support for the
Zybo target. Stock Yosys cannot read this array's unpacked
ports directly. Tests require Icarus Verilog (`iverilog` and `vvp`); compile and
run logs go to `build/systolic_array/<configuration>/`.

Without Bash, run synthesis from a Vivado command prompt or PowerShell with
Vivado on `PATH`:

```text
vivado -mode batch -source scripts/synth.tcl -tclargs all xc7z020clg400-1 10
```

## Buffered array feeds

Set `ACT_BANKS` to the number of activation feeds to build into `systolic_array`.
For each enabled bank, set `a_start_col` to the first column of its partition and
assert `a_feed_en`. Each beat on `a_feed` contains one unskewed activation per row.
The array skews the rows internally and injects the beat at the configured column.
`a_request` and `a_valid` transfer a beat on the same rising edge. On an array
advance, an empty bank injects a bubble and other banks can keep streaming.

For one tile spanning all 12 columns, enable only bank 0, set its `a_start_col`
to 0, and enable all 12 bits of `mul_en_in`. Send all 12 activations in one beat.
The array delays row `r` by `r` enabled clocks, and each PE forwards the
activation to the next column on the next enabled clock. Counting the first
PE advance as 0, the first sample's bottom results appear at advances 11 through
22 in columns 0 through 11. Keep advancing after the final beat to drain those
results, watching `mul_en_out` per column. For a downstream interface that
needs a simultaneous vector, delay each column's data and valid by `11 - c`
additional advances.

Assert `w_feed_en` for columns that need weights. On `w_request && w_valid`, the
column accepts one weight from `w_in`. Send `ROWS` weights per column, bottom row
first. The columns can load in parallel. Pulse `w_commit` when `w_tile_ready` is
high and the previous tile has drained. Weight loading can proceed during an
activation stall or computation.
Drive `mul_en_in` for the columns that should compute, and use `mul_en_out` to
identify their results. Drain the affected streams before reassigning bank heads.

`ACT_BANKS=0` selects the direct-feed interface using `a_in`, `w_load`, and `w_swap`.

## Layout

| Folder | What lives there |
|---|---|
| `spec/` | `regmap.yaml`: registers and layer descriptor (source of truth) |
| `sw/py/` | Golden model, quantization, vector generation, cycle model, analysis |
| `rtl/` | Synthesizable SystemVerilog (`rtl/pkg/dnn_pkg.sv` holds shared parameters) |
| `tb/` | `common/` shared UVM kit, one UVM env folder per RTL module, `smoke/` |
| `fw/` | Bare-metal C for the Arm core |
| `fpga/` | Vivado batch Tcl and constraints (run on the Vivado PC) |
| `scripts/` | Test runners and generators |
| `third_party/` | Accellera UVM 2020.3.1 (pinned) |
| `results/` | Tooling report, decision log, cycle-model write-up, reports |
