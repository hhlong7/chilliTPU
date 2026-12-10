/*
 * main.c - bare-metal test app for the Arm core (Zynq PS). One app for all three bitstreams:
 * it reads INFO.VARIANT and runs what that bitstream can run.
 *
 * Per run: LeNet-5 on tenant A and on tenant B (or A alone), Y checked word for word against
 * vectors_lenet.h, guard words around each Y region checked, then one line over UART:
 *     RESULT design=<m2|paper|ours-seq|ours-equal|ours-dyn>[-noov] workload=<lenet_x1|lenet_x2>
 *            cycles=<CYCLES> cycles_a=<T0_CYCLES> cycles_b=<T1_CYCLES> pass=<0|1>
 * CYCLES counts from CTRL.START, so it must equal the mt_top simulation exactly
 * (tb/mt_top prints the same numbers as "CYCLES ..." lines).
 *
 * Build: Vitis standalone app on the PC, from the XSA of fpga/build.tcl. Add fw/src/ and the
 * generated dnn_regs.h (`make regs`) and vectors_lenet.h (`make fw-vectors`).
 */
#include <stdint.h>
#include "dnn_driver.h"
#include "dnn_regs.h"
#include "vectors_lenet.h"

#ifdef DNN_HOST_SIM           /* make fw-sim: fw/sim/fw_host.cpp prints and records the lines */
int fw_print(const char *fmt, ...);
#define PRINT fw_print
#endif
#if defined(__has_include) && !defined(PRINT)
#if __has_include("xil_printf.h")
#include "xil_printf.h"
#define PRINT xil_printf
#endif
#endif
#ifndef PRINT
#include <stdio.h>
#define PRINT printf
#endif

#define ROWS 12u
#define COLS 12u
#define GUARD 0xFFFFFFFFu

typedef struct {
    dnn_layer_t L[LENET_LAYERS];
} net_t;

/* Same layout as tb/mt_top/mt_top_pkg.sv: layers packed from 0, Y from 1 with one guard word
 * before and after each layer's region, starting at y. share != NULL: reuse its X/W/bias
 * (M2's tenant B, whose Y then starts where A's ends). */
static uint32_t place(net_t *net, const net_t *share, uint32_t y)
{
    uint32_t x = 0, w = 0, b = 0, left = 0;
    for (int i = 0; i < LENET_LAYERS; i++) {
        const lenet_layer_t *v = &lenet[i];
        dnn_layer_t *L = &net->L[i];
        L->m = v->m; L->kt = v->kt; L->nt = v->nt; L->n = v->n;
        L->scale = v->scale; L->shift = v->shift; L->relu = v->relu;
        if (share) {
            L->x_base = share->L[i].x_base; L->w_base = share->L[i].w_base; L->b_base = share->L[i].b_base;
        } else {
            L->x_base = x; L->w_base = w; L->b_base = b;
            x += v->kt * v->m; w += v->nt * v->kt * ROWS; b += v->nt + 1u;
        }
        L->y_base = y;
        y += v->m * v->nt + 2u;
    }
    for (int i = LENET_LAYERS - 1; i >= 0; i--) {
        const lenet_layer_t *v = &lenet[i];
        left += v->m * v->kt * ((v->n + 2u) / 3u);
        net->L[i].work = left;
    }
    return y;                              /* first free Y address */
}

static void load_inputs(int t, const net_t *net)
{
    for (int i = 0; i < LENET_LAYERS; i++) {
        const lenet_layer_t *v = &lenet[i];
        const dnn_layer_t *L = &net->L[i];
        dnn_load(t, DNN_BUF_CMD_STORE_X_SHIFT, L->x_base, v->x, v->kt * v->m, 3);
        dnn_load(t, DNN_BUF_CMD_STORE_W_SHIFT, L->w_base, v->w, v->nt * v->kt * ROWS, 3);
        dnn_load(t, DNN_BUF_CMD_STORE_BIAS_SHIFT, L->b_base, v->bias, v->nt, 12);
    }
}

static void fill_y(int t, const net_t *net)
{
    for (int i = 0; i < LENET_LAYERS; i++)
        dnn_fill_y(t, net->L[i].y_base - 1u, net->L[i].m * net->L[i].nt + 2u, GUARD);
}

/* Returns the number of wrong bytes (guards included). untouched: every word must still be GUARD. */
static uint32_t check_y(int t, const net_t *net, int untouched)
{
    uint32_t bad = 0, word[3];
    for (int i = 0; i < LENET_LAYERS; i++) {
        const lenet_layer_t *v = &lenet[i];
        const dnn_layer_t *L = &net->L[i];
        dnn_fetch_y(t, L->y_base - 1u, word);
        bad += (word[0] != GUARD) + (word[1] != GUARD) + (word[2] != GUARD);
        for (uint32_t m = 0; m < v->m; m++)
            for (uint32_t q = 0; q < v->nt; q++) {
                dnn_fetch_y(t, L->y_base + m * v->nt + q, word);
                for (uint32_t c = 0; c < COLS; c++) {
                    uint32_t n = q * COLS + c;
                    uint8_t got = (uint8_t)(word[c / 4u] >> (8u * (c % 4u)));
                    if (untouched) bad += got != 0xFFu;
                    else if (n < v->n) bad += got != v->y[m * v->n + n];
                }
            }
        dnn_fetch_y(t, L->y_base + v->m * v->nt, word);
        bad += (word[0] != GUARD) + (word[1] != GUARD) + (word[2] != GUARD);
    }
    return bad;
}

/* Prints every layer's Y as read back from the hardware, for scripts/show_layers.py:
 *     DUMP design=<d> tenant=<t> layer=<i> name=<conv1..fc3> m=<M> n=<N>
 *     Y <m> <hex>      N bytes of row m, two lowercase hex digits each, lane n = chars 2n..2n+1
 * Hex is built in a buffer and printed with %s (xil_printf has no %02x guarantee). */
static void dump_y(const char *d, int tbuf, int tenant, const net_t *net)
{
    static const char *names[LENET_LAYERS] = {"conv1", "conv2", "fc1", "fc2", "fc3"};
    static const char hex[] = "0123456789abcdef";
    char line[2u * 16u * COLS + 1u];               /* up to 16 N tiles = 192 bytes per row */
    uint32_t word[3];
    for (int i = 0; i < LENET_LAYERS; i++) {
        const lenet_layer_t *v = &lenet[i];
        const dnn_layer_t *L = &net->L[i];
        PRINT("DUMP design=%s tenant=%d layer=%d name=%s m=%u n=%u\r\n",
              d, tenant, i, names[i], (unsigned)v->m, (unsigned)v->n);
        for (uint32_t m = 0; m < v->m; m++) {
            uint32_t k = 0;
            for (uint32_t q = 0; q < v->nt; q++) {
                dnn_fetch_y(tbuf, L->y_base + m * v->nt + q, word);
                for (uint32_t c = 0; c < COLS && q * COLS + c < v->n && k + 2u < sizeof line; c++) {
                    uint8_t got = (uint8_t)(word[c / 4u] >> (8u * (c % 4u)));
                    line[k++] = hex[got >> 4];
                    line[k++] = hex[got & 15u];
                }
            }
            line[k] = '\0';
            PRINT("Y %u %s\r\n", (unsigned)m, line);
        }
    }
}

static const char *design_name(int variant, unsigned mode, unsigned overlap)
{
    static const char *ours[2][4] = {
        {"ours-seq-noov", "ours-1-noov", "ours-equal-noov", "ours-dyn-noov"},
        {"ours-seq", "ours-1", "ours-equal", "ours-dyn"}};
    if (variant == DNN_VARIANT_M2) return "m2";
    if (variant == DNN_VARIANT_PAPER) return "paper";
    return ours[overlap & 1u][mode & 3u];
}

/* One scenario, as in mt_top_pkg.sv: A+B, the same again, then A alone. */
static int scenario(int variant, unsigned mode, unsigned overlap,
                    const net_t *a, const net_t *b, int tb)
{
    uint32_t c[3], c2[3], bad;
    int rc, fails = 0;
    const char *d = design_name(variant, mode, overlap);

    dnn_set_mode(mode, overlap);
    fill_y(0, a);
    fill_y(tb, b);
    dnn_list_clear(0);
    dnn_list_clear(1);
    for (int i = 0; i < LENET_LAYERS; i++) dnn_list_push(0, &a->L[i]);
    for (int i = 0; i < LENET_LAYERS; i++) dnn_list_push(1, &b->L[i]);
    dnn_setup(0, 1, 0);
    dnn_setup(1, 1, 0);

    rc = dnn_run(c);
    bad = check_y(0, a, 0) + check_y(tb, b, 0);
    PRINT("RESULT design=%s workload=lenet_x2 cycles=%u cycles_a=%u cycles_b=%u pass=%d\r\n",
          d, (unsigned)c[0], (unsigned)c[1], (unsigned)c[2], rc == 0 && bad == 0);
    fails += rc != 0 || bad != 0;
    static int dumped;                                /* once per program run, after CYCLES */
    if (!dumped) {
        dumped = 1;
        dump_y(d, 0, 0, a);
        dump_y(d, tb, 1, b);
        PRINT("DUMP end\r\n");
    }

    fill_y(0, a);
    fill_y(tb, b);
    rc = dnn_run(c2);                                 /* rerun: same lists, same cycles */
    bad = check_y(0, a, 0) + check_y(tb, b, 0);
    if (c2[0] != c[0] || c2[1] != c[1] || c2[2] != c[2]) {
        PRINT("ERROR design=%s rerun cycles %u, first run %u\r\n", d, (unsigned)c2[0], (unsigned)c[0]);
        fails++;
    }
    fails += rc != 0 || bad != 0;

    fill_y(tb, b);
    dnn_setup(1, 0, 0);
    rc = dnn_run(c);
    bad = check_y(0, a, 0) + check_y(tb, b, 1);
    PRINT("RESULT design=%s workload=lenet_x1 cycles=%u cycles_a=%u cycles_b=0 pass=%d\r\n",
          d, (unsigned)c[0], (unsigned)c[1], rc == 0 && bad == 0);
    fails += rc != 0 || bad != 0;
    return fails;
}

int main(void)
{
    static net_t a, b;
    int fails = 0;
    int variant = dnn_variant();

    PRINT("\r\nchilliTPU M4 board test\r\n");
    if (variant < 0) {
        PRINT("FAIL register map version mismatch: INFO=0x%08x\r\n", (unsigned)dnn_rd(DNN_INFO_ADDR));
        return 1;
    }
    PRINT("variant %d\r\n", variant);

    uint32_t y_end = place(&a, 0, 1);
    if (variant == DNN_VARIANT_M2) {
        place(&b, &a, y_end);             /* one buffer set: B reuses A's inputs, own Y region */
        load_inputs(0, &a);
        fails += scenario(variant, 0, 0, &a, &b, 0);
    } else {
        place(&b, 0, 1);
        load_inputs(0, &a);
        load_inputs(1, &b);
        if (variant == DNN_VARIANT_PAPER) {
            fails += scenario(variant, 1, 0, &a, &b, 1);
        } else {
            fails += scenario(variant, 2, 1, &a, &b, 1);
            fails += scenario(variant, 3, 1, &a, &b, 1);
            fails += scenario(variant, 0, 1, &a, &b, 1);
            fails += scenario(variant, 2, 0, &a, &b, 1);
        }
    }
    PRINT("%s board variant=%d failures=%d\r\n", fails ? "FAIL" : "PASS", variant, fails);
    return fails != 0;
}
