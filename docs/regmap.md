# Register map: how to use it, and what each module owes the others

Registers, offsets and bits are defined in `spec/regmap.yaml` (version 2). `make regs` turns them
into SystemVerilog, C and Python constants, so use the generated names and never type an offset.
Buffer layout (which matrix element goes in which word): `docs/datapath.md`.

One map serves all three bitstreams. `INFO.VARIANT` says which one is loaded:

| VARIANT | Core | Two networks run | MODE register |
|---|---|---|---|
| 0 M2 | `dnn_core` | one after the other, A's list then B's, whole array | reads 0, writes ignored |
| 1 paper | `mt_core` | 2 + 2 slices, one shared X feed, no weight-load overlap | reads mode 1, overlap 0 |
| 2 ours | `mt_core` | feed per tenant; mode and overlap from MODE | read/write |

```
Arm --AXI-Lite--> axil_regs --register bus--> mt_top --layer lists, START--> mt_core (or dnn_core)
                                                 |  ^                              |
                                                 |  +--status, cycles, done--------+
                                                 +--buffer window--> tenant buffers
```

## The control register and layer lists

- Each tenant has a **layer list** of up to 8 layers (block `T0` at 0x100, `T1` at 0x200).
  Write a layer's fields (`LAYER_*`, `*_BASE`, `QUANT`, `WORK`), then `LIST.PUSH`. Nothing runs yet.
- `CTRL.START` (the control register) starts every tenant whose `SETUP.ENABLE` = 1. On the same
  clock all their lists go into the core, one layer per cycle, and `CYCLES` starts from 0.
- A tenant is done when every layer in its list has finished. `STATUS.DONE` (global) goes high
  when every enabled tenant is done. Per-tenant `CYCLES` stop at that tenant's done.
- After `START`, nothing depends on the bus, so `CYCLES` does not depend on bus timing or polling.
- The lists stay after a run: `START` again reruns them on the same buffers.
- In the M2 build the lists run one layer at a time on `dnn_core`, A's list then B's. There is
  one set of buffers, so B's layers must point at A's X, W and bias (`BUF_CMD.TENANT` = 1 is ignored).

## Running two networks (firmware and the mt_top testbench do the same steps)

1. Read `INFO`. Stop if `VERSION` is not `REGMAP_VERSION`. Read `VARIANT`.
2. Ours only: write `MODE`.
3. Load X, W and bias for each tenant. Write the first word address to `BUF_ADDR`. Then for each
   word write `BUF_DATA0..2` (bias: `0..11`), then `BUF_CMD` = the `STORE_*` bit and `TENANT`.
   `BUF_ADDR` moves to the next word by itself.
4. For each tenant: `LIST.CLEAR`, then for each layer write its fields and `LIST.PUSH`.
   Write `SETUP` (`ENABLE`, `MAX_SLICES`).
5. Write `CTRL.OVF_CLR`, then `CTRL.START`.
6. Poll `STATUS` until `DONE` = 1. Check `OVF` = 0. Read `CYCLES`, `T0_CYCLES`, `T1_CYCLES`.
7. Read Y. Write the first word address to `BUF_ADDR`. For each word write `BUF_CMD` = `FETCH_Y`
   and `TENANT`, then read `BUF_DATA0..2`.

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
- `DONE` must already be 0 after the `START` response.

## Between axil_regs and mt_top (register bus)

`axil_regs` is a plain AXI4-Lite slave; it knows no addresses. `mt_top` decodes them, holds
`BUF_ADDR` and `BUF_DATA`, and drives the core's buffer ports directly.

| Signal | Direction | Meaning |
|---|---|---|
| `wr_en`, `wr_addr[11:0]`, `wr_data[31:0]` | to mt_top | a write; held until `wr_ack` |
| `wr_ack` | to axil_regs | write done; the B response goes out after it (same cycle allowed) |
| `rd_en`, `rd_addr[11:0]` | to mt_top | a read; held until `rd_ack` |
| `rd_data[31:0]`, `rd_ack` | to axil_regs | read data, taken in the cycle of `rd_ack` |

- `mt_top` holds `wr_ack` for `BUF_CMD.FETCH_Y` until the Y word is in `BUF_DATA0..2`.
- A `BUF_CMD` is carried out only if exactly one command bit is set and the tenant is idle;
  otherwise it is acknowledged, does nothing, and `BUF_ADDR` does not move.
- `bias` uses the low 9 bits of the address (512 words).

Layer fields may be written while a run is in progress; only `LIST.PUSH` copies them, and
`LIST.PUSH`, `LIST.CLEAR` and `MODE` writes are ignored while `STATUS.BUSY` = 1.
