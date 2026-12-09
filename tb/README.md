# Testbenches

Every RTL module has a full UVM environment in `tb/<module>/` (PROJECT_PLAN.md section 6).

```
tb/<module>/
  <module>_if.sv     interface
  <module>_pkg.sv    UVM classes: item, sequences, agents, ref model, scoreboard, coverage, env, tests
  <module>_sva.sv    assertions, bound to the DUT in tb_top.sv
  tb_top.sv          clock/reset, DUT, interface, config_db, run_test()
  files.f            source list (repo-relative), shared by Verilator and xsim
  tests.txt          "<uvm_test_name> <seed>" lines that `make sim` runs
```

`tb/common/` is the shared kit. `tb/smoke/` is a working UVM example: copy its structure.

## Running

```bash
make sim TB=pe          # one env (Verilator, Mac)
make sim                # every env listed in TBS in the Makefile
make sim-xsim TB=pe     # xsim (Vivado PC; needs bash)
```

The array also has a standalone directed test for matrix products, stalls,
partition gates, and shadow-weight loading/swapping. Run it with Icarus Verilog
from the repo root (Bash):

```bash
bash scripts/run_tb.sh                # all six configurations
bash scripts/run_tb.sh 12 12          # one geometry
bash scripts/run_tb.sh 2 3 4 16       # geometry and widths
```

The equivalent commands for a single default directed test are:

```bash
mkdir -p build/systolic_array
iverilog -g2012 -s tb_systolic_array_directed -o build/systolic_array/directed.vvp \
  rtl/pkg/dnn_pkg.sv rtl/pe.sv rtl/systolic_array.sv tb/systolic_array/tb_directed.sv
vvp build/systolic_array/directed.vvp
```

`tb/two_tenant/` runs two tenants on one 12x12 array cut into four slices, each tenant
with its own weights, inputs, start time and stalls, at every split of the slices. It
is plain SystemVerilog, not UVM, but `make sim` runs it like the others
(`make sim TB=two_tenant`).

`tb/mt_core/` is the M4 gate: two tenants on `mt_core`, checked bit for bit against golden.
`mt_one_test` runs every layer case on each tenant alone at every slice limit, `mt_two_test`
runs random layer pairs in all four sharing modes, and `mt_net_test` runs LeNet-5 + LeNet-5 and
prints the cycle table used in `results/m4.md`. Overlap is tested off and on, with random stalls.
Add `+MTDEBUG=<n>` to print tenant A's controller state for n cycles.

`tb/mt_top/` is the board path: the three bitstream variants of `mt_top`, driven only through
AXI-Lite with the register sequence the firmware uses (`tb/common/axil_if.sv`). One test per
variant (`mt_top_m2_test`, `mt_top_paper_test`, `mt_top_ours_test`); all three DUTs share one
AXI-Lite master and only the selected one gets a clock. CYCLES is checked against the numbers in
`results/m4.md`, the numbers the board must print.

Each test must print exactly one `PASS <tb>.<test> seed=<s>` or `FAIL ...` line.

Generate the D5 fixtures with `make vectors` before running the array-core
bench (`make sim TB=systolic_array`) or the default regression. The array-core
bench checks seven single-tile cases through skew, array, and deskew. Its
sequence loads all shadow weight rows bottom first, pulses `w_swap`, then
feeds one bundle per enabled edge. With the first feed accepted at edge 0,
deskew samples the first column at edge `ROWS + 1`. Its common input valid
stays high through edge `M - 1 + ROWS + COLS` for a continuous M-row tile.
The consumer samples aligned row m at enabled edge `m + 1 + ROWS + COLS`
(latency 25 for 12×12). Keep advancing through that final sample. A separate
diagnostic inserts one bubble and holds the core on the first result. The
scoreboard uses accepted input history for row identity and checks scalar
valid separately.
The runner treats a missing PASS line, any UVM_ERROR or UVM_FATAL, or a non-zero exit as a failure.
Logs go to `build/<tb>/`.

## Simulator support (keep testbenches portable)

| Feature | Verilator 5.048 (Mac) | xsim (Vivado PC) |
|---|---|---|
| UVM 2020.3.1 classes, factory, config_db, sequences, TLM | Yes (tested 2026-11-12, needs `+define+UVM_NO_DPI`) | Expected yes (confirm in M0) |
| Constrained `randomize()` | Yes (tested) | Yes |
| Immediate / concurrent assertions, `cover property` | Yes | Yes |
| `covergroup` / coverpoints / bins | **No: silently ignored, reports 0%** | Yes: **use xsim for coverage numbers** |
| UVM DPI features (regex, HDL backdoor) | No (`UVM_NO_DPI`) | Avoid, to stay portable |

Add rows here when you find something that works in one simulator and not the other.
