/*
 * dnn_driver.h - thin driver over the AXI-Lite registers of mt_top (register map v2).
 *
 * Register offsets come from the generated dnn_regs.h (spec/regmap.yaml, `make regs`).
 * The call sequence is the one in docs/regmap.md ("Running two networks") and in
 * tb/mt_top/mt_top_pkg.sv, which checks it against the RTL.
 */
#ifndef DNN_DRIVER_H
#define DNN_DRIVER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef DNN_BASEADDR
#define DNN_BASEADDR 0x40000000u   /* M_AXI_GP0 address of mt_top in fpga/build.tcl */
#endif

enum { DNN_VARIANT_M2 = 0, DNN_VARIANT_PAPER = 1, DNN_VARIANT_OURS = 2 };

typedef struct {
    uint32_t m, kt, nt, n;
    uint32_t x_base, w_base, b_base, y_base;
    uint32_t scale, shift, relu;
    uint32_t work;                 /* work left from this layer on; dynamic mode only */
} dnn_layer_t;

uint32_t dnn_rd(uint32_t ofs);
void     dnn_wr(uint32_t ofs, uint32_t value);

/* INFO: returns the variant, or -1 if the register map version does not match. */
int  dnn_variant(void);
/* MODE: ignored by the M2 and paper bitstreams. */
void dnn_set_mode(unsigned mode, unsigned overlap);

/* Buffer window. cmd_lsb is a DNN_BUF_CMD_*_SHIFT; per_word is 3 (X, W, Y) or 12 (bias). */
void dnn_load(int tenant, unsigned cmd_lsb, uint32_t addr, const uint32_t *words,
              uint32_t count, unsigned per_word);
void dnn_fill_y(int tenant, uint32_t addr, uint32_t count, uint32_t pattern);
void dnn_fetch_y(int tenant, uint32_t addr, uint32_t out[3]);

/* Layer lists and setup. */
void dnn_list_clear(int tenant);
void dnn_list_push(int tenant, const dnn_layer_t *layer);
void dnn_setup(int tenant, int enable, unsigned max_slices);

/* CTRL.START, wait for DONE. cycles[0] = total, [1] = tenant A, [2] = tenant B.
 * Returns 0, or -1 on accumulator overflow, -2 on timeout. */
int  dnn_run(uint32_t cycles[3]);

#ifdef __cplusplus
}
#endif

#endif /* DNN_DRIVER_H */
