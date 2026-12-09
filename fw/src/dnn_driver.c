/*
 * dnn_driver.c - see dnn_driver.h.
 *
 * Plain volatile accesses: the PL register window (M_AXI_GP0) is device memory in the
 * standalone BSP's translation table, so accesses are not cached or merged.
 */
#include "dnn_driver.h"
#include "dnn_regs.h"

#ifndef DNN_HOST_SIM   /* host sim (fw/sim/) supplies dnn_rd/dnn_wr that drive the RTL's AXI pins */
static volatile uint32_t *const regs = (volatile uint32_t *)DNN_BASEADDR;

uint32_t dnn_rd(uint32_t ofs)             { return regs[ofs / 4u]; }
void     dnn_wr(uint32_t ofs, uint32_t v) { regs[ofs / 4u] = v; }
#endif

static uint32_t tenant_base(int tenant) { return tenant ? DNN_T1_BASE : DNN_T0_BASE; }

int dnn_variant(void)
{
    uint32_t info = dnn_rd(DNN_INFO_ADDR);
    if (((info & DNN_INFO_VERSION_MASK) >> DNN_INFO_VERSION_SHIFT) != DNN_REGMAP_VERSION) return -1;
    return (int)((info & DNN_INFO_VARIANT_MASK) >> DNN_INFO_VARIANT_SHIFT);
}

void dnn_set_mode(unsigned mode, unsigned overlap)
{
    dnn_wr(DNN_MODE_ADDR, (mode << DNN_MODE_MODE_SHIFT) | ((overlap & 1u) << DNN_MODE_OVERLAP_SHIFT));
}

void dnn_load(int tenant, unsigned cmd_lsb, uint32_t addr, const uint32_t *words,
              uint32_t count, unsigned per_word)
{
    uint32_t cmd = (1u << cmd_lsb) | ((uint32_t)tenant << DNN_BUF_CMD_TENANT_SHIFT);
    dnn_wr(DNN_BUF_ADDR_ADDR, addr);                  /* moves to the next word by itself */
    for (uint32_t i = 0; i < count; i++) {
        for (unsigned j = 0; j < per_word; j++) dnn_wr(DNN_BUF_DATA0_ADDR + 4u * j, words[i * per_word + j]);
        dnn_wr(DNN_BUF_CMD_ADDR, cmd);
    }
}

void dnn_fill_y(int tenant, uint32_t addr, uint32_t count, uint32_t pattern)
{
    for (unsigned j = 0; j < 3; j++) dnn_wr(DNN_BUF_DATA0_ADDR + 4u * j, pattern);
    dnn_wr(DNN_BUF_ADDR_ADDR, addr);
    for (uint32_t i = 0; i < count; i++)
        dnn_wr(DNN_BUF_CMD_ADDR, (1u << DNN_BUF_CMD_STORE_Y_SHIFT) | ((uint32_t)tenant << DNN_BUF_CMD_TENANT_SHIFT));
}

void dnn_fetch_y(int tenant, uint32_t addr, uint32_t out[3])
{
    dnn_wr(DNN_BUF_ADDR_ADDR, addr);
    dnn_wr(DNN_BUF_CMD_ADDR, (1u << DNN_BUF_CMD_FETCH_Y_SHIFT) | ((uint32_t)tenant << DNN_BUF_CMD_TENANT_SHIFT));
    for (unsigned j = 0; j < 3; j++) out[j] = dnn_rd(DNN_BUF_DATA0_ADDR + 4u * j);
}

void dnn_list_clear(int tenant)
{
    dnn_wr(tenant_base(tenant) + DNN_TENANT_LIST_OFS, 1u << DNN_TENANT_LIST_CLEAR_SHIFT);
}

void dnn_list_push(int tenant, const dnn_layer_t *L)
{
    uint32_t b = tenant_base(tenant);
    dnn_wr(b + DNN_TENANT_LAYER_M_OFS, L->m);
    dnn_wr(b + DNN_TENANT_LAYER_KT_OFS, L->kt);
    dnn_wr(b + DNN_TENANT_LAYER_NT_OFS, L->nt);
    dnn_wr(b + DNN_TENANT_LAYER_N_OFS, L->n);
    dnn_wr(b + DNN_TENANT_X_BASE_OFS, L->x_base);
    dnn_wr(b + DNN_TENANT_W_BASE_OFS, L->w_base);
    dnn_wr(b + DNN_TENANT_BIAS_BASE_OFS, L->b_base);
    dnn_wr(b + DNN_TENANT_Y_BASE_OFS, L->y_base);
    dnn_wr(b + DNN_TENANT_QUANT_OFS, (L->scale << DNN_TENANT_QUANT_SCALE_SHIFT) |
                                     (L->shift << DNN_TENANT_QUANT_SHIFT_SHIFT) |
                                     ((L->relu & 1u) << DNN_TENANT_QUANT_RELU_SHIFT));
    dnn_wr(b + DNN_TENANT_WORK_OFS, L->work);
    dnn_wr(b + DNN_TENANT_LIST_OFS, 1u << DNN_TENANT_LIST_PUSH_SHIFT);
}

void dnn_setup(int tenant, int enable, unsigned max_slices)
{
    dnn_wr(tenant_base(tenant) + DNN_TENANT_SETUP_OFS,
           ((uint32_t)(enable != 0) << DNN_TENANT_SETUP_ENABLE_SHIFT) |
           (max_slices << DNN_TENANT_SETUP_MAX_SLICES_SHIFT));
}

int dnn_run(uint32_t cycles[3])
{
    uint32_t st;
    uint32_t polls = 0;
    dnn_wr(DNN_CTRL_ADDR, 1u << DNN_CTRL_OVF_CLR_SHIFT);
    dnn_wr(DNN_CTRL_ADDR, 1u << DNN_CTRL_START_SHIFT);
    do {
        st = dnn_rd(DNN_STATUS_ADDR);
        if (++polls > 100000000u) return -2;
    } while (!(st & DNN_STATUS_DONE_MASK));
    cycles[0] = dnn_rd(DNN_CYCLES_ADDR);
    cycles[1] = dnn_rd(DNN_T0_CYCLES_ADDR);
    cycles[2] = dnn_rd(DNN_T1_CYCLES_ADDR);
    return (st & DNN_STATUS_OVF_MASK) ? -1 : 0;
}
