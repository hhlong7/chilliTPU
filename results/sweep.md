# Array size sweep: `dnn_core` at 8x8, 12x12, 14x14

**Cycles: MEASURED in RTL simulation (Verilator). Area: ESTIMATED with Yosys.** Vivado's numbers
come from `scripts/synth.sh` on the PC (`docs/board-runbook.md`, step 4) and go next to these in
`make report`.

The design is 12x12. The other sizes are a build-time override for this sweep only
(`make sim-size N=<n>`, which passes `+define+DNN_ROWS/DNN_COLS` to `rtl/pkg/dnn_pkg.sv`); the
two-tenant `mt_core` stays 12x12.

## Correctness

At every size, `dnn_core_layer_test` (seeds 1 and 7: 23 layer cases each, with stray host
traffic while busy) and `dnn_core_net_test` (the 5 real LeNet-5 layers) PASS bit for bit against
the same golden vectors. The vectors do not depend on the tile size.

## LeNet-5, batch 1, one network

| Array | MEASURED cycles (RTL sim) | vs 12x12 | ESTIMATED LUT | ESTIMATED FF | ESTIMATED BRAM36 | ESTIMATED DSP |
|---|---:|---:|---:|---:|---:|---:|
| 8x8 | 29,733 | 1.39x slower | 4,175 (8%) | 6,334 | 36 (26%) | 68 (31%) |
| **12x12** | **21,422** | 1.00x | 7,147 (13%) | 12,592 | 50 (36%) | 148 (67%) |
| 14x14 | 19,701 | 1.09x faster | 9,157 (17%) | 16,548 | 58 (41%) | 200 (91%) |

Cycles are `dnn_core`'s own counter, start to done, summed over the 5 layers (the 12x12 number is
the M2 baseline in `results/log.md`). xc7z020: 53,200 LUT, 140 BRAM36, 220 DSP.

- **DSPs set the size.** One DSP48E1 per PE plus 4 for the requantize lanes: 68, 148, 200. A
  14x14 `dnn_core` alone uses 91% of the DSPs, and the two-tenant core adds about 26 DSPs more at
  12x12 (174 for `paper`/`ours`, `results/m4.md`), so 14x14 would not leave room for it. 12x12 is
  the largest square array the two-tenant design fits with.
- **Bigger is not much faster for LeNet-5.** 14x14 has 36% more PEs than 12x12 but saves only 8%
  of the cycles. LeNet's narrow layers cannot use the extra columns: conv1 has N = 6 output
  channels (6 of 12 or 14 columns busy), conv2 has 16 (two N tiles at either size), fc3 has 10.
  Idle columns in a one-network run are what sharing the array between two networks recovers (M4).
- 8x8 runs 39% longer than 12x12 with 44% of the PEs.

Reproduce: `make sim-size N=8`, `make sim-size N=14` (logs in `build/dnn_core_<n>x<n>/`),
`python3 scripts/presynth.py dnn_core ROWS=<n> COLS=<n> --name dnn_core_<n>x<n>`.
