this is notes for everything that was covered before going into m3

dnn core: it is the single tenant accelerator core, joins the tile control and datapath together

-tile control sends one command per (nt,kt) pass, and the datapath's done goes back to tile control's dp done
-busy gate: evey host write to x/w/bias/y and every y read is and-gate with !busy. without this logic, the datapath would acp host writes whenver it sits idle between two passes of the same layer, and that would corrupt a running layer
-cycles counter: resets when a start is accepted, counts while busy, and holds after done => it will become the cycles register
-ports: same names as tile control's config ports plus the datapath buffer ports


datapath change:

-new parameter bias_depth = 512, before the bias buffer was 4096 deep like others
-check datapath.md in docs/


updates:

how the files are connected together

dnn_core                      the whole single-tenant accelerator
├── tile_ctrl                 "which tile next?"  (the boss)
└── datapath                  "do one tile"       (the worker)
    ├── bram_sdp  x_mem       input activations X
    ├── bram_sdp  w_mem       weights W
    ├── bram_sdp  bias_mem    bias
    ├── bram_sdp  y_mem       final INT8 outputs Y
    ├── skew_buf              staggers X into the array
    ├── systolic_array        grid of pe (3×3 here, 12×12 real)
    │     └── pe × 9          multiply + add
    ├── deskew_buf            un-staggers the column sums
    ├── accum_mem             adds K-tiles together (has its own bram_sdp)
    └── out_stage             bias, ReLU, scale, round, clamp to INT8
dnn_pkg                       shared constants (ROWS, COLS, widths), used by all


bram_sdp.sv: memory with one write n read door
=>
every clk:
    if wr enable => mem[wr addr] = wr data
    if rd enable => rd data = mem[rd addr]
    (next cycle)
    rd valid = rd en from last cycle
=>if read and write the same addy in one cycle, get the old val
=> if rd enable is low, rd data keeps its last value

called 5 times for x mem, w mem, bias mem, y mem and inside accum mem block


pe.sv is a mult add cell
=> register inside it: w shadow, w active, a out, psum out, mul en out
on every clk:
    if wload => w shadow = w in
weight shifts in from the pe above
    if w swap: w active = w shadow
the new weight becomes the one in use
    if en: a out = a in
pass the input to the right
    mul en out = mul en in
pass the column down
    if mul en in: psum out = psum in + a in x w active
    else: psum out = psum in
column switched off: add nothing
w out = w shadow
the pe below loads from me


systolic_array.sv => j a grid of PEs wired toghether

for each row r and col c: place pe(r, c)
    pe(r, c).a in = row r's input if c == 0,
    else pe(r, c-1).a out => inputs flow right
    pe(r, c).psum in = 0 if r == 0, 
    else pe(r - 1, c).psum out => sums flow down
    pe(r, c).w_in = column c's new weight if r == 0, 
    else pe(r-1, c).w_out => weights shift DOWN
column c's output = pe(last row, c).psum_out


skew_buf.sv: make each row wait one cycle longer than the row above

input: one X row = one val for each array row
row r goes thru r + 1 registers
so val r of X row m enters array row r at cycle m + 1 + r
all registers only move when advance = 1

=> sum moves down one PE a cycle, row 1's input has to arrive one cycle after row 0's, else wrong sum is added

deskew_buf.sv: undoing the staircase at the bottom

column c's sum leaves the array one cycle after col c-1
col c goes through cols - c registers
so all col of output row m come out together
all registers only move when advance = 1


accum_mem.sv: adding up the pieces of K

input: one row of int32 sums + tag (row number m, first k, last k)
if first k: old = 0 
-no memory read
else
-old = memory[m]
-fwd if the same row was j written
sum = old + new
if last k:
-send sum to out stage
the row is finsihed
else:
-memory[m] = sum
save it for the next k tile
if any add ovflw int32: ovflw = 1


out_stage.sv: turning an int32 sum into an int8 answer

for each lane (2 lanes), as a 3-stage pipeline:
    S1: s = acc + bias;  if relu and s < 0: s = 0
    S2: p = s × scale
    S3: q = (p + 2^(shift-1)) >> shift (round half up)
        out = clamp(q, -128, 127)
scale, shift and relu travel with the data


datapath.sv: do one tile from start to finish

when idle and a command arrives (cmd_valid): save it, go to LOAD
LOAD:   read w_mem rows bottom-up (w_base+ROWS-1 ... w_base), shift each into the array
SWAP:   pulse w_swap; all PEs start using the new weights
PRIME:  start reading x_mem[x_base]
FEED:   for m = 0 .. M-1:  push X row m into skew_buf with tag {m, first_k, last_k}
DRAIN:  keep advancing 1 + ROWS + COLS times so the last row comes out
FINISH: if last_k, wait until all M output rows are in y_mem; then done = 1 for one cycle

running at the same time:
    advance = running AND (no row arriving, OR accum_mem is ready)
    tags shift through a 1+ROWS+COLS long pipe, so each tag meets its row at accum_mem
    mul_en[c] = (c < n)                  switch off columns past N
    serializer: split each finished row into beats of 2 columns, paired with bias
    packer: collect the INT8 beats into one row, write y_mem[y_base + m × stride]
host buffer ports work only while the datapath is idle


tile_ctrl.sv: walk all the tiles of a layer

on start: save M, KT, NT, N, bases, scale, shift, relu
for nt in 0 .. NT-1:                     N tiles (output columns, 12 at a time)
    for kt in 0 .. KT-1:                 K tiles (inner dimension, 12 at a time)
        send the datapath one command:
            x_base = x0 + kt × M          w_base = w0 + (nt × KT + kt) × ROWS
            bias   = b0 + nt              y_base = y0 + nt,  y_stride = NT
            n = min(12, N - nt × 12)      first_k = (kt == 0)   last_k = (kt == KT-1)
        wait for the datapath's done
done = 1, busy = 0


dnn_core.sv: putitng them tgt

tile ctrl drives datapath
host writes and y reads are passed thru only while busy = 0
cycle = 0 on start, +1 every cycle while busy


for example:

for all mat mul:
w = X x Y
w_biased = w + [bias i, bias j, bias k]
w relu = max(0, w biased) => changing every neg to 0
scale = n * w
shift = left/right shift
=> scale 5 shift 2 => shift 2 to right => / 4 => mult 5 divide by 4


eg:

X (M=3 × K=3)        W (K=3 × N=3)       bias = [1, 0, 3]
[ 1  2  3 ]          [ 1  0 -1 ]          relu = on
[ 4  0 -1 ]          [ 2  1  0 ]          scale = 5, shift = 2   (multiply by 5/4)
[ 2  5  1 ]          [ 0  1  1 ]

=> the host loads the buffers (busy = 0, dnn core lets the writes thru)

x_mem[0] = [1, 2, 3]      one X row per word
x_mem[1] = [4, 0,-1]
x_mem[2] = [2, 5, 1]
w_mem[0] = [1, 0,-1]      one W row per word (W row r = weights for array row r)
w_mem[1] = [2, 1, 0]
w_mem[2] = [0, 1, 1]
bias_mem[0] = [1, 0, 3]

=> writes the config (M=3, KT=1, NT=1, N=3, bases 0, scale 5, shift 2, relu 1) and pulses start

=> tile contrl sends one cmd
k = 3 fits in 3 rows and n = 3 fits in 3 columns, so kt = nt = 1 and theres exactly one pass:

xbase 0, wbase 0, bias 0, ybase 0, stride 1, m 3, n 3, first k 1, last k 1
waits in WAIT, busy = 1, host is now locked

=> datapath load and swap
-reads w mem bottom up(addr 2, 1, 0) and shifts each word into the top of the array

after load 1: row0 = w row 2
after load 2: row0 = w row 1, row 1 = w row 2
after laod 3: row0 = w row 0, row 1 = w row 1, row 2 = w row 2, each row has its own

swap copies shadow to active, now pe(r,c) holds w[r][c]

         col0 col1 col2
row 0  [  1    0   -1 ]
row 1  [  2    1    0 ]
row 2  [  0    1    1 ]


=> prime and feed, x goes thru skew_buf

cycle   row0: c0 c1 c2   row1: c0 c1 c2   row2: c0 c1 c2
  1          m0  .  .         .  .  .          .  .  .
  2          m1 m0  .        m0  .  .          .  .  .
  3          m2 m1 m0        m1 m0  .         m0  .  .
  4           . m2 m1        m2 m1 m0         m1 m0  .
  5           .  . m2         . m2 m1         m2 m1 m0
  6           .  .  .         .  . m2          . m2 m1
  7           .  .  .         .  .  .          .  . m2

Rule: PE(r, c) works on X row m at cycle m + 1 + r + c. Row r is r cycles late because of skew, and column c is c cycles late because inputs move right one PE a cycle.


=> sums run down each col inside the array

X row 0 = [1, 2, 3] going down col 0 (weights 1,2,0):

PE(0,0): 0 + 1×1 = 1
PE(1,0): 1 + 2×2 = 5
PE(2,0): 5 + 3×0 = 5   => leaves the bottom: 5 (X·W[0][0])

X row 1 = [4, 0, −1] going down column 2 (weights −1, 0, 1):

PE(0,2):  0 + 4×(-1) = -4
PE(1,2): -4 + 0×0    = -4
PE(2,2): -4 + (-1)×1 = -5  => -5


=> deskew_buf lines them up:

For output row 0, column 0 leaves first, then column 1, then column 2. Column c waits 3 − c cycles (3, 2, 1), so [5, 5, 2] comes out together, then [4, −1, −5], then [12, 6, −1]. Meanwhile the tag pipe (1 + 3 + 3 = 7 slots) delivers tag m at the same moment as row m.


=> accum mem:

first k = 1, so theres no memory read and old = 0, last k = 1, so the row is finished and goes straight out:


=> out stage

beat 0:  lane0 = col0 (acc 5, bias 1)     lane1 = col1 (acc 5, bias 0)
beat 1:  lane0 = col2 (acc 2, bias 3)     lane1 = empty (keep = 0)

          S1 +bias,relu    S2 ×5     S3 (p+2)>>2, clamp
col0:     5+1 = 6           30         8
col1:     5+0 = 5           25         6
col2:     2+3 = 5           25         6

Row 1: [4+1, −1+0, −5+3] = [5, −1, −2]. ReLU makes it [5, 0, 0], giving [6, 0, 0].
Row 2: [13, 6, 2] gives [16, 8, 3]


=> y mem

y_mem[0] = [ 8, 6, 6]
y_mem[1] = [ 6, 0, 0]
y_mem[2] = [16, 8, 3]    matches the expected Y

