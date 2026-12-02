# Register map: how to use it, and what each module owes the others

Registers, offsets and bits are defined in `spec/regmap.yaml`. `make regs` turns them into
SystemVerilog, C and Python constants, so use the generated names and never type an offset.
Buffer layout (which matrix element goes in which word): `docs/datapath.md`.

```
Arm --AXI-Lite--> axil_regs --settings, start-------------> dnn_core
                      |  ^                                     ^
                      |  +--status, cycles------(from dnn_core)|
                      +--buffer window--> buf_adapter --buffer ports
```

## Running one layer (firmware and the system testbench do the same steps)

1. Read `INFO`. Stop if `VERSION` is not `REGMAP_VERSION`.
2. Load X, W and bias. For each buffer, write the first word address to `BUF_ADDR`. Then for
   each word write `BUF_DATA0..2` (bias: `0..11`), then the `STORE_*` bit to `BUF_CMD`.
   `BUF_ADDR` moves to the next word by itself.
3. Write the layer settings: `LAYER_*`, `*_BASE` and `QUANT`.
4. Write `CTRL.OVF_CLR`, then `CTRL.START`.
5. Poll `STATUS` until `DONE` = 1. Check `OVF` = 0 and read `CYCLES`.
6. Read Y. Write the first word address to `BUF_ADDR`. For each word write `BUF_CMD.FETCH_Y`,
   then read `BUF_DATA0..2`.

Example, X row 0 = [4, 0, -1, 0, ...]: `BUF_DATA0 = 0x00FF0004`, `BUF_DATA1 = 0`,
`BUF_DATA2 = 0`, `BUF_CMD = STORE_X`. Lane 0 is in the low byte.

## Rules for axil_regs

- Aligned 32-bit accesses only. A write with any `WSTRB` bit low is ignored.
- Unmapped addresses, writes to `ro` and reads of `wo` registers answer OKAY, do nothing and
  read 0. (An error response would crash the bare-metal app with a data abort.) Unused bits read 0.
- `rw` registers reset to 0.
- `wo` bits are one-clock pulses. Writing 0 does nothing.
- **A read that starts after a write response must see the result of that write.** This matters
  twice: `DONE` must already be 0 after the `START` response, and `BUF_DATA0..2` must already hold
  the Y word after the `FETCH_Y` response. The Y buffer takes a clock to answer, so hold the
  `BUF_CMD` response until the data is in.
- `INFO.ROWS` and `INFO.COLS` come from the module parameters, `VERSION` from `REGMAP_VERSION`.
- `BUSY`, `DONE`, `OVF` and `CYCLES` are wires from `dnn_core`, not copies.

## Between axil_regs and the buffer adapter

`axil_regs` holds `BUF_ADDR` and `BUF_DATA`. The adapter only turns commands into buffer accesses.

| Signal | Direction | Meaning |
|---|---|---|
| `buf_cmd[4:0]` | to adapter | one-clock pulses, same bit order as `BUF_CMD` |
| `buf_addr[11:0]`, `buf_wdata[383:0]` | to adapter | current register values; `BUF_DATA0` is the low 32 bits |
| `buf_addr_inc` | to axil_regs | pulse: command accepted, add 1 to `BUF_ADDR` |
| `buf_rvalid`, `buf_rdata[95:0]` | to axil_regs | Y word: load into `BUF_DATA0..2` |

- The adapter drops every command while `busy` = 1 and does not pulse `buf_addr_inc`. Firmware can
  therefore see a dropped command: `BUF_ADDR` did not move.
- Set one `BUF_CMD` bit per write.
- `bias` uses the low 9 bits of the address (512 words).

Layer settings may be written while a layer runs. `dnn_core` samples them only at `START`.
