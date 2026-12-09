# M4 design: two networks on one array

**Status: BUILT in RTL (2026-12-08), on branch `hhlong7/m4`.** All five steps pass in simulation,
bit exact: `make sim TB=mt_core`. RTL cycle counts: `results/m4.md`. Section 9 lists what the RTL
settled differently from this draft. Cycle counts in sections 1 to 6 are still the model ESTIMATES
the design was planned with; the RTL numbers are in `results/m4.md`.

## 1. Goal

Run two networks (tenants) at the same time and keep more of the array busy.

| Two LeNet-5, batch 1 | Cycles | Speedup | Array used |
|---|---:|---:|---:|
| Today's core, one after the other | 42,634 | 1.00x | 9% |
| + 12 output lanes | 35,414 | 1.20x | 11% |
| + weight load overlap | 24,982 | 1.71x | 16% |
| + two partitions, one feed each | 18,174 | **2.35x** | **21%** |

The last step alone is 24,982 / 18,174 = 1.37x. Report that number for partitioning and 2.35x for
the whole design. Overlap and output lanes also help a single network.

## 2. Structure

The array is cut into **four slices of 3 columns**. A tenant owns 1 to 4 neighbouring slices, so
partition widths are 3, 6, 9 or 12.

```
 tenant A: tile_ctrl, tenant_ctrl, X/W/bias/Y buffers, skew        tenant B: the same
        |                                                                  |
        v A feed            (slice 0 also has an A/B mux)                  v B feed
   +-----------+ mux +-----------+ mux +-----------+ mux +-----------+
   |  slice 0  |---->|  slice 1  |---->|  slice 2  |---->|  slice 3  |    array, 12 rows
   +-----------+     +-----------+     +-----------+     +-----------+
   deskew, accum,    the same          the same          the same
   3 output lanes
        A grows from the left  --->              <---  B grows from the right
```

| Part | Count | Notes |
|---|---|---|
| X, W, bias, Y buffers, `skew_buf`, `tile_ctrl`, `tenant_ctrl` | one per tenant | |
| `deskew_buf` (COLS=3), `accum_mem` (COLS=3), `out_stage` (LANES=3) | one per slice | existing modules, other parameters |
| `systolic_array` | one | changed, see 3.1 |
| `part_ctrl` | one | decides who owns each slice |

- With 3 lanes per slice, a row leaves in one beat, so the output stage no longer stalls the array.
- A grows from the left and B from the right, so free slices stay together. Only four 2:1 muxes per
  row are needed: A or B at slice 0, left neighbour or B at slices 1 to 3.
- When only one tenant is active it can own all four slices. That is the sequential mode.
- `dnn_core` stays as it is. M4 goes in new files, so the M3 board demo is never at risk.

Hand count, to be confirmed by synthesis: about 94 of 140 BRAM36 and 168 of 220 DSP48.

## 3. The details that can go wrong

### 3.1 Array control becomes per column
`en`, `w_load` and `w_swap` are global today. Each column must follow the tenant that owns it.
Otherwise one tenant's weight swap changes the other tenant's weights in the middle of a pass.

Use one control bit per slice, with a `SLICE_COLS` parameter that defaults to `COLS`. That default means one
slice, so `datapath` and the 8x8 and 14x14 sweeps (not multiples of 3) keep working. M4 sets it to 3.

### 3.2 The result tag travels with the data
Each slice gets its own tag (valid, row, first_k, last_k). A partition's first slice uses the tenant's
tag after 1 + 12 + 3 cycles, and each next slice uses it 3 cycles later. Slices never need lining up
with each other, because each one writes its own accumulator and its own Y bank. The drain then
shrinks with the partition by itself. With a fixed drain of 25, two fully connected networks gain
nothing from splitting; with this they gain about 1.16x.

### 3.3 Weight load overlap
Every PE already has a shadow weight and an active weight. After a swap the shadow is free, so the
next pass's weights can load while the current pass streams and drains.

- Count edges from the one that accepts X row 0 of the pass. PE(r, c) uses its weight for row m at
  edge `m + 1 + r + c`. For a partition of width w, the last use is at edge `M + 10 + w`.
- **Earliest safe swap: edge `M + 10 + w`.** One edge earlier gives wrong results.
- The next pass's row 0 may be accepted on that same edge. Allow a few spare cycles at first.
- Count only edges where the tenant advances.
- Load `bias`, `scale`, `shift` and `relu` for the next pass only after the old pass's last row has
  left the output stage, and before the new pass's first row reaches it.
- Overlap works only while the tenant keeps the same slices. When its width changes, it finishes the
  old pass completely first.

### 3.4 Buffers: same packing, four banks
Outputs are still packed 12 to a word, so vectors, firmware and `docs/datapath.md` do not change.
W, bias and Y are each split into four banks of 3 lanes with separate addresses.

- Output group `g = n / 3` lives in bank `g mod 4`, in N word `q = g / 4`.
- A partition covering groups `g0 .. g0 + w/3 - 1` can cross into the next word. Those banks use
  `q + 1`, the others use `q`.
- Group g must reach slice `start + (g - g0)`. That is a 4-way rotate of the banks, and Y uses the
  reverse rotate.

Example, width 6, N = 20 (7 groups; the last one has 2 outputs, not 3):

| N tile | Outputs | Groups | Bank, word |
|---|---|---|---|
| 0 | 0-5 | 0, 1 | (0, q0) (1, q0) |
| 1 | 6-11 | 2, 3 | (2, q0) (3, q0) |
| 2 | 12-17 | 4, 5 | (0, q1) (1, q1) |
| 3 | 18-19 | 6 | (2, q1) |

At width 9 the second tile covers groups 3, 4 and 5, so it reads bank 3 at q0 and banks 0 and 1 at q1.

## 4. Sharing the array: part_ctrl

Widths are decided **between N tiles**. Once per layer is too coarse: in the model it loses to no
partitioning in 44% of random mixes.

| Mode | Widths with two active tenants | Feed |
|---|---|---|
| 0 sequential | earliest tenant gets all 4 slices | own |
| 1 paper-style | 2 and 2 | shared: only one tenant may stream X at a time |
| 2 equal, own feed | 2 and 2 | own |
| 3 dynamic, own feed | from the work left | own |

With one active tenant, every mode gives it all 4 slices.

Each layer in a tenant's queue carries `work`: the work left in the network from that layer on.
The rule for dynamic mode needs no divider:

```
if      work_A > 2 * work_B : A gets 3 slices, B gets 1
else if work_B > 2 * work_A : A gets 1 slice,  B gets 3
else                        : 2 and 2
then: a tenant never gets more slices than ceil(outputs left / 3); spare slices go to the other
```

This picks the split that minimizes `max(work_A / slices_A, work_B / slices_B)` (checked for all work
values up to 119). Dynamic widths are **not** a guaranteed win: on average they about tie with equal.

Handshake, once per N tile: `tile_ctrl` asks for slices, and `part_ctrl` answers with the first slice
and the count. A tenant that must shrink gives slices back at its next N tile, after it has drained.
A tenant that holds no slices starts with the free ones now (at least one) and grows at a later
N tile; it does not wait for its full share.

**Layers must follow each other without gaps.** If a tenant looks idle between two layers, the other
one takes its slices and it has to wait. So each tenant has a small queue of layer settings (8 deep)
and an `active` bit that firmware holds from its first layer to its last.

## 5. What we can run

All layers of a network are loaded first, then run back to back, so the cycle counter measures the
array and not the Arm.

| Network, batch 1 | W words | X words | Fits in 4096? |
|---|---:|---:|---|
| LeNet-5 | 3912 | 2599 | yes, just |
| MNIST-FC 784-128-10 | 8844 | 77 | **no** |
| MNIST-FC 784-48-10 (would need training) | 3216 | 70 | yes |
| CIFAR CNN | 23208 | 6326 | no |

Start with LeNet-5 + LeNet-5. For two different networks, train a 48-wide MNIST-FC.
LeNet-5 at batch 4 needs 10,396 X words and a split conv1, so run it only in simulation with a deeper X buffer.

## 6. Build order

Each step keeps the earlier tests passing. Targets are model estimates; investigate anything more than 5% off.

| Step | Build | Done when | Target, LeNet-5 |
|---|---|---|---|
| 1 | Slices + one tenant on all 12 columns, no overlap. Y is banked already: each slice writes its part of a row 3 cycles after the slice before it | all 23 layer cases and 5 LeNet layers bit exact | 17,707 cycles for one |
| 2 | Banked W and bias, and the rotate; one tenant at every width and start slice | the same cases bit exact at widths 3, 6 and 9 | |
| 3 | Second tenant, fixed 6 and 6, own feeds | both outputs bit exact at once, with random start offsets | 28,350 for two |
| 4 | Weight load overlap | same tests; a swap one edge early must fail them | 12,491 for one, 18,174 for two |
| 5 | `part_ctrl`: the four modes and resizing | random layers and arrivals bit exact, no hangs | |

Step 3 is already a working two-tenant demo. If time runs out after it, that is what we show.

Assertions from step 3 on: a slice never has two owners; a column's `w_load`, `w_swap` and `en` come only
from its owner; ownership changes only when the slice is drained; each accumulator only takes rows
tagged by its owner.

## 7. Who does what

Long builds all of the M4 core (steps 1 to 5), with one PR per step. The others take M3, so neither waits for the other.
Dates assume the demo is on Dec 10 (not confirmed).

| Who | M3 | After that |
|---|---|---|
| Long | reviews only | M4 steps 1 to 5 |
| Phuong | buffer adapter, then `dnn_top` and its env | reviews the M4 PRs (wrote the M2 datapath) |
| Carter | `axil_regs`, AXI-Lite test agent | registers for tenant 1, layer queue, mode and work |
| Andrew | board smoke test, `dnn_core` synthesis, `build.tcl`, firmware | synthesis of the step 1 slices |

| Date | M4 work | Checkpoint |
|---|---|---|
| Dec 2 | agree on section 8; `systolic_array` per-column control and feed muxes | old array and `dnn_core` tests still pass |
| Dec 3 | slice and `tenant_ctrl` (step 1) | one LeNet-5 bit exact |
| Dec 4 | banked buffers, `tile_ctrl` widths (step 2) | bit exact at widths 3, 6, 9 and 12 |
| Dec 5-6 | second tenant (step 3) | **two LeNet-5 at once, bit exact** |
| Dec 7 | `part_ctrl` (step 5, can be written and tested alone earlier) or overlap (step 4) | see the rule below |
| Dec 8 | the other one; stop adding RTL at the end of the day | full regression passes |
| Dec 9 | M5 runs: every mode on the same workloads | results table |

**Rule for Dec 7:** if step 3 passed on time, do overlap first. If it is late, do `part_ctrl` first, because
dynamic partitioning is the point of the project and overlap is the extra.

Two tenants on the board is a stretch goal. The plan is one network on the board and two in simulation.

## 8. Settled (2026-12-08)

1. Slices of 3 columns, with buffers copied per tenant: built that way.
2. New files beside `dnn_core`: yes. `dnn_core` and its tests are unchanged (LeNet-5 still 21,422 cycles).
3. Second network: LeNet-5 again. Two different networks are covered by pairing LeNet-5 with a mix of
   layer cases, and by random layer pairs in `mt_two_test`.

## 9. What the RTL settled

| Topic | Built |
|---|---|
| Files | `mt_core` (top), `tenant_ctrl` (queue, N/K tile walk, weight loader, feeder, tags), `part_ctrl`, `out_slice` (deskew + accumulator + 3-lane output stage per slice) |
| Grants | `part_ctrl` answers each N tile with keep, change, or a new count. Change means: finish everything in flight, release all slices, ask again. A tenant with no slices starts with the free ones. |
| Settings per tile | Each tile gets a settings id (sid, 4 per tenant). Bias, Y address, output count, scale, shift and relu go into entry sid of each slice; every row carries its sid. So rows of two tiles can be in the array at once. A sid is reused only after all M x G Y rows of its tile are written. |
| Overlap | A runtime input, `overlap_en`, so one build measures both. The swap waits for the first safe edge (section 3.3); the feeder adds one cycle after it. Overlap continues across N tiles and layers while the slice count stays the same. |
| Work | Carried in each layer descriptor, not a separate register. |
| Output groups past ceil(N/3) | In the last Y word they are not written (they keep whatever was there). Lanes past N inside a computed group are 0, as in M2. |
| Mul_En | 1 on every column of an owned slice. Padded weights are zero, so unused lanes add nothing, and their outputs are masked. |
| Test knobs | `max_slices` per tenant (limits its count) and `hold` per tenant (freezes its advance). |
