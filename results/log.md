# Decisions and results log

Newest at the bottom. One entry per decision or result: date, what, why. Gate sign-offs go here too.

## 2026-11-12
- Project plan written (PROJECT_PLAN.md). No fixed owners; tasks picked at meetings. Systolic array + dynamic partitioning RTL done together as a group.
- Verilator is the primary simulator on the Mac; xsim on the Vivado PC is the cross-check and the coverage simulator.
- Every RTL module gets a full UVM env. Accellera UVM 2020.3.1 vendored in `third_party/uvm-core/` (commit 78c0654).
- Result: UVM 2020.3.1 runs in Verilator 5.048 (smoke test: 50 transactions, 0 errors). Covergroups are not supported in Verilator.
- Milestone 0 skeleton created: folder layout, Makefile (`sim`, `lint`, `sim-xsim`, stubs for the rest), stub files for every RTL module, UVM env skeleton per module, shared kit stubs, Python/firmware/FPGA stubs.
- `make sim` → `PASS smoke.smoke_test seed=1`, `PASS smoke.smoke_test seed=42`, `== SIM PASS`. `make lint` → all 11 RTL stubs lint clean.
- Open for M0 gate: run `make sim-xsim TB=smoke` on the Vivado PC.


Long: 
- Spec frozen (D1): requantize rounds half up (add 1 << (shift-1), arithmetic shift right; shift = 0 skips rounding). scale = unsigned 16-bit, shift = 5-bit (0..31), bias = INT32, acc + bias computed at 33 bits.
- D2: out_stage has OUT_LANES = 2 requantize lanes (2 DSP48E1 each), so the 14x14 sweep stays under 220 DSPs.
- D3: tiling order is N tiles outer, K tiles inner, all M rows streamed per tile; accum_mem holds M x width INT32.
- D4/D5: adopted the proposals in docs/meeting-2026-11-12.md (1-cycle PE hops, global array enable, weight shift chain down columns, per-column Mul_En; meta.txt key=value vectors).- D6 (pooling + layout): pooling is 2x2 MaxPool only (LeNet-5 switched from AvgPool), run on the Arm side on INT8 layer outputs; no pooling RTL. Exact because max commutes with requantize (scale >= 0). Activations are INT8 NCHW; weights export as W[K, N] (Linear: weight.T, Conv: weight.reshape(N, -1).T, K ordered (c, i, j)); im2col rows ordered (b, oy, ox). Reference: golden.im2col / conv2d / maxpool2d, quantize.int8_forward. model.json format_version 2.
- Result: vecgen.py writes 43 unit cases (layer, systolic_array, out_stage) in the D5 layout, plus per-layer network cases from a quantized model (`--model-dir`). Every expected value comes from golden.py. acc_expected.hex (INT32, before bias) added for systolic_array/accum_mem checks.
- Added train.py (MNIST/CIFAR training, calibration, export, float vs INT8 accuracy), gen_regs.py (regmap.yaml -> SV/C/Python with validation), analyze.py (MEASURED vs ESTIMATED tables -> results/report.md). Board UART contract proposed: `RESULT design=<sequential|equal|proportional> workload=<name> cycles=<n> pass=<0|1>`.

## 2026-11-18
- Merged #12 (skew_buf), #13 (deskew_buf), #14 (bram_sdp + accum_mem). bram_sdp and accum_mem are in TBS; a planted-bug check (6 RTL bugs) failed every test, so the envs catch real errors.
- Bug found after merge, fixed on `hhlong7/skew-deskew-fix`: skew_buf and deskew_buf were each one cycle off at one edge. skew_buf gave row 0 its own register (delay 1) and row r r stages (delay r), so rows 0 and 1 left together; in the array that adds X[m][0] to X[m+1][1..11] (silently wrong Y). deskew_buf did the same mirrored: columns 10 and 11 had equal delay, so each output bundle paired row m with row m-1 in column 11.
  - Rule now written in both file headers: skew_buf delays row r by r+1 advances; deskew_buf delays column c by COLS-c advances. Every lane is a plain delay line, no special-case lane.
  - Why the module tests passed: the scoreboards copied the RTL structure, so they predicted the same wrong delays. Both scoreboards are now spec-level (a history of accepted bundles, row r = bundle from r+1 advances ago), and the old RTL fails them on the first bundle. Lesson: a scoreboard should model the spec, not mirror the RTL.
  - skew_buf and deskew_buf added to TBS.

## 2026-11-22
- Array-core UVM passed seven D5 single-tile cases and a rerun with a bubble and a stall (91 rows total). The consumer samples each row 25 enabled edges after acceptance on the 12×12 array. The scoreboard tracks accepted rows and checks scalar valid separately. See `tb/README.md` for the weight, feed, and drain schedule.
- A temporary skew RTL change that advanced row 1 one edge early failed the same test with accumulator mismatches. Added `systolic_array` to TBS.

## 2026-11-28
- Datapath uses native array-width BRAM words and one command per K-tile pass, with N tiles outside the K loop. The layout and command contract for the host and `tile_ctrl` are in `docs/datapath.md`.
- With testbench-issued commands, all 23 layer vectors passed. The test checked final INT32 accumulations, 453 packed Y words, and 1855 core stall cycles. Added `datapath` to TBS. The M2 gate still requires the same run with the real `tile_ctrl`.
