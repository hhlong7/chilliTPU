# Single-tenant datapath interface

`rtl/datapath.sv` connects the X, weight, bias, and Y BRAMs to the skew buffer,
systolic array, deskew buffer, accumulator, and output stage. The interface
below is the contract for the testbench, `tile_ctrl`, and a future host adapter.

## Native buffer layout

X, W, bias, and Y have separate address spaces. Every address and stride on the
datapath ports counts **native BRAM words**. Lane 0 is in the lowest bits. The
default array is 12 rows by 12 columns, with INT8 X/W/Y and INT32 bias.

Let `KT = ceil(K / ROWS)` and `NT = ceil(N / COLS)`. All indices are zero based.
In the table, `m` indexes the matrix row, `kt` and `nt` index the K and N tiles,
and `r` indexes a weight row within its tile.

| Buffer | Word width (default) | Native address | Lane contents |
|---|---:|---|---|
| X | `ROWS*8` (96) | `x_base + kt*M + m` | Lane `r` is `X[m, kt*ROWS + r]`. |
| W | `COLS*8` (96) | `w_base + (nt*KT + kt)*ROWS + r` | Lane `c` is `W[kt*ROWS + r, nt*COLS + c]`. |
| Bias | `COLS*32` (384) | `bias_base + nt` | Lane `c` is `bias[nt*COLS + c]`. |
| Y | `COLS*8` (96) | `y_base + m*NT + nt` | Lane `c` is `Y[m, nt*COLS + c]`. |

The loader gathers elements by matrix index and zero-pads out-of-range lanes
in each X, W, and bias word. The datapath writes zeros to inactive Y lanes.
Every W tile reserves `ROWS` words, including padded rows. The D5 text files
remain flat row-major matrices. The shared vector reader's flat 32-bit packing
remains available for transport. A loader must gather and repack each native
word, especially where a partial tile cuts through a flat 32-bit word. A future
32-bit host adapter can expose each native word as consecutive low-word-first
32-bit chunks and zero-fill any unused high bits in the final chunk. That
adapter and its bus address map are separate work.

The testbench uses the four native write ports and the Y read port while
`cmd_ready` is high. Complete writes and reads before issuing a tile command.
Writes occur at the rising edge. The synchronous Y read returns `y_rd_valid`
and `y_rd_data` after the edge that samples `y_rd_en`. The Y packer owns the Y
write port during a command. Out-of-range addresses and address overflow are
caller errors. Choose depths and bases that fit the layer and never exceed
`ACC_DEPTH` matrix rows. Default depth is 4096 words for the X, W and Y buffers, `BIAS_DEPTH` = 512 words for the bias buffer (bias addresses use the low bits), and
1024 accumulator rows.

## Controller commands

The caller loops over **N tiles outside, K tiles inside** (D3). Issue one
command for each `(nt, kt)` pass over all M rows, using these fields:

| Field | Value |
|---|---|
| `cmd_x_base` | `x_base + kt*M` |
| `cmd_w_base` | `w_base + (nt*KT + kt)*ROWS`, the address of weight row 0 |
| `cmd_bias_addr` | `bias_base + nt` |
| `cmd_y_base` | `y_base + nt` |
| `cmd_y_stride` | `NT`, in native words |
| `cmd_m` | `M` in the range 1 through `ACC_DEPTH` |
| `cmd_n` | `min(COLS, N - nt*COLS)` in the range 1 through `COLS` |
| `cmd_first_k`, `cmd_last_k` | `kt == 0`, `kt == KT-1`. Both are high for a single K tile. |
| `cmd_scale`, `cmd_shift`, `cmd_relu` | Layer requantization settings |

Hold `cmd_valid` and the command fields stable until a rising edge with
`cmd_ready`. The datapath latches the fields at acceptance. It reads W from
the bottom row to the top row, shifts the weights into the shadow registers,
pulses weight swap, primes the one-cycle X read, and feeds all rows in
increasing order. It keeps advancing during drain until the last tagged
result is accepted by the accumulator. Commands are sequential and the
datapath does not overlap one command's weight load with another's compute.

`done` pulses for one clock when the pass finishes. For a nonfinal K tile,
that means the last partial sum has been written. For the final K tile, it
means all packed Y rows have been written and are available for readback.
Wait for `done` before issuing another pass. Follow the first/last flags
across all K tiles for an N tile so the accumulator reuses and then releases
the correct row values. `ovf` is a sticky accumulator status, cleared by
reset or `ovf_clr`.

## Timing and stalls

With the first X bundle accepted at enabled edge 0, deskew's common input
valid covers enabled edges `ROWS + 1` through `M - 1 + ROWS + COLS`, inclusive.
The accumulator samples row `m` at enabled edge `m + 1 + ROWS + COLS`, or
25 enabled edges after its own input acceptance for the default array. A
separate tag pipeline carries valid, row address and first/last K flags.
The accumulator address is `m`. Each K tile for the same N tile uses the
same accumulator addresses.
Its final valid qualifies the accumulator input. Skew and deskew scalar
output valid are not used to identify result rows.

The accumulator's backpressure freezes the X read position, skew, PE array,
deskew, and tags together. The output path continues draining. The
serializer releases the accumulator row when its last beat enters
`out_stage`. It uses fixed framing of `ceil(COLS / OUT_LANES)` beats, even
for narrow N tiles. Each beat carries bias and `keep` bits for its real
columns. The Y packer assembles beats in order and writes one word per row,
incrementing its native address by `cmd_y_stride`. With the default six
beats, once the output path limits throughput, the final K pass can drain
roughly one row every six cycles. Fill, drain, and short tiles affect the
overall stall fraction.

## Verification

Run `make vectors` and `make sim TB=datapath`. The UVM testbench drives the
tile commands in the specified order, compares finalized accumulator rows
and Y readback against the D5 vectors, checks Y write addresses and counts,
and exercises output backpressure and partial tiles. The M2 controller gate
uses the same cases with the real `tile_ctrl` issuing those commands.
