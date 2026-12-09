# Array size sweep: `dnn_core` at 8x8, 12x12, 14x14

**Cycles: MEASURED in RTL simulation (Verilator). Area: Vivado 2026.1 out-of-context synthesis
of `dnn_core` (`scripts/synth.sh`, reports in `results/vivado/synth_dnn_core*/`), with the earlier
Yosys estimate beside it.**

The design is 12x12. The other sizes are a build-time override for this sweep only
(`make sim-size N=<n>`, which passes `+define+DNN_ROWS/DNN_COLS` to `rtl/pkg/dnn_pkg.sv`); the
two-tenant `mt_core` stays 12x12.

## Correctness

At every size, `dnn_core_layer_test` (seeds 1 and 7: 23 layer cases each, with stray host
traffic while busy) and `dnn_core_net_test` (the 5 real LeNet-5 layers) PASS bit for bit against
the same golden vectors. The vectors do not depend on the tile size.

## LeNet-5, batch 1, one network

| Array | Cycles (RTL sim) | vs 12x12 | LUT (Vivado) | FF (Vivado) | BRAM36 (Vivado) | DSP (Vivado) | LUT / DSP (Yosys est.) |
|---|---:|---:|---:|---:|---:|---:|---:|
| 8x8 | 29,733 | 1.39x slower | 7,808 (15%) | 5,305 | 34 (24%) | 4 | 4,175 / 68 |
| **12x12** | **21,422** | 1.00x | 15,697 (30%) | 10,483 | 49.5 (35%) | 4 | 7,147 / 148 |
| 14x14 | 19,701 | 1.09x faster | 20,743 (39%) | 13,759 | 56.5 (40%) | 4 | 9,157 / 200 |

Cycles are `dnn_core`'s own counter, start to done, summed over the 5 layers (the 12x12 number is
the M2 baseline in `results/log.md`). xc7z020: 53,200 LUT, 140 BRAM36, 220 DSP.

- **Vivado builds the INT8 multipliers from LUTs, not DSPs.** Only 4 DSPs at every size (the
  requantize lanes). Yosys had mapped one DSP per PE, which made 14x14 look DSP-bound; it is
  not. The LUT count is what grows with the array: about 1.3x per step from 8x8 to 14x14.
- **14x14 would fit.** `dnn_core` at 14x14 uses 39% of the LUTs; the two-tenant `ours` at 12x12
  uses 46% (`results/vivado/ours/`), so a 14x14 two-tenant core would very likely fit too. 12x12
  is the spec size, not the device limit.
- **Bigger is not much faster for LeNet-5.** 14x14 costs 32% more LUTs than 12x12 but saves only
  8% of the cycles. LeNet's narrow layers cannot use the extra columns: conv1 has N = 6 output
  channels (6 of 12 or 14 columns busy), conv2 has 16 (two N tiles at either size), fc3 has 10.
  Idle columns in a one-network run are what sharing the array between two networks recovers (M4).
- 8x8 runs 39% longer than 12x12 with half the LUTs.
- **Timing does not depend on the array size.** At an 8 ns target all three sizes miss by the
  same 2.46 ns on the same path (requantize in `out_stage`: 20 logic levels, 15 of them carry
  chain), so the core's limit is about 95 MHz, set by requantize, not the PE grid. The board runs
  at 50 MHz, where all three bitstreams meet timing with about 3 ns to spare.

Reproduce: `make sim-size N=8`, `make sim-size N=14` (logs in `build/dnn_core_<n>x<n>/`),
`python3 scripts/presynth.py dnn_core ROWS=<n> COLS=<n> --name dnn_core_<n>x<n>` (Yosys),
`CLK_PERIOD_NS=8 bash scripts/synth.sh dnn_core "ROWS=<n> COLS=<n>"` (Vivado, on the PC).
