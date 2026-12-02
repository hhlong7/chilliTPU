# Cycle model: does a shared feed port cap the gains from partitioning? (Milestone 1)

**All numbers here are ESTIMATES from `sw/py/cyclemodel.py`, not measurements.** Full tables:
`results/cyclemodel_sweep.md` (`python3 sw/py/cyclemodel.py --sweep --out results/cyclemodel_sweep.md`).

## Question

The paper splits the array's columns between networks (tenants) so they run at the same time.
Inputs (X) enter the array only at its left edge and flow right through every column. If all
partitions share that one feed, only one tenant can stream at a time, and the others wait even
though their columns are free. Does that cap the gain from partitioning, and by how much?

## Model

- Weight-stationary ROWS x COLS = 12 x 12 array, one cycle per PE hop (D4).
- D3 tiling: N tiles outer, K tiles inner, all M rows streamed per pass.
- Partitions resize only between passes. Allowed widths: 2, 3, 4, 6, 8, 12 columns.
- Policies:
  - **sequential**: the whole array goes to one network at a time, in arrival order;
  - **equal** (paper): COLS / n_active each;
  - **proportional** (ours): share by remaining MACs, capped at the layer's remaining N,
    snapped to an allowed width, leftover columns to whoever saves the most passes.
- Feed:
  - **A, shared**: one tenant streams X at a time;
  - **B, per-partition**: each partition has its own X feed, through a 2:1 mux per row at its
    left edge, plus its own buffer read port and skew.
- Shadow weights: off (weight load and compute serialized, as the paper describes) or on (the
  next pass's weights load while the current pass streams).
- Workloads, 50 random mixes per setting (seed 1, 10,800 runs in total):
  - zoo: LeNet-5, MNIST-FC and a small CIFAR CNN;
  - random: 2 to 6 layers with log-uniform shapes;
  - similar: every tenant runs the same model.

  Each mix has 2 or 4 tenants, batch 1, 8 or 32, and staggered arrivals.
- Metric: speedup = sequential makespan / policy makespan (> 1 means partitioning wins).
  Geometric mean over mixes.

## Result

| shadow | feed | equal (paper) | proportional (ours) | proportional beats equal |
|---|---|---|---|---|
| off | A shared | 0.72x | 0.75x | 62% of mixes |
| off | **B per-partition** | 1.10x | **1.13x** | 64% |
| on | A shared | 0.61x | 0.64x | 58% |
| on | **B per-partition** | 1.04x | **1.07x** | 63% |

- **Yes, the shared feed caps it, and then some.** With one feed, partitioning is 25-36% *slower*
  than running the networks one after another. The tenants take turns on the feed anyway, and
  each turn only gets part of the array.
- **A feed per partition removes the cap.** The same policies then run 4-13% *faster* than
  sequential, and up to 1.68x on the best mixes.
- **Proportional vs equal widths is a small effect.** Proportional wins in about 60% of mixes,
  by about 3% on average. The feed matters roughly ten times more than the width policy.
- Shadow weights help sequential the most (its utilization rises from 46% to 60%), so they
  shrink the relative gain from partitioning while still lowering the absolute cycle counts.

## Decision this supports (for the group)

Make **per-partition feed injection** the headline improvement over the paper (PROJECT_PLAN
section 4, M4 footnote). Proportional widths stay as a smaller second improvement. The paper
gives no cycle-level feed timing, so it could not have shown this either way; the shared feed
is our reading of its design, and the report should say so.

## Caveats

- Estimates only. M5 measures the same comparison in RTL simulation and, if time allows, on the board.
- The current single-tenant RTL (`rtl/datapath.sv`) does **not** overlap weight load with compute,
  so its numbers should be compared with the **shadow off** rows. The overlap version of the
  controller is kept on branch `hhlong7/tile-ctrl-overlap`.
- Cost of the fix: each partition needs its own X buffer read port, skew buffer and command
  stream, not just the muxes (PROJECT_PLAN risk #6). That is the main M4 hardware work.
- v1 of the model counts free columns only (it ignores contiguity) and assumes partitions
  resize only between passes.
