// fw_host.cpp - runs the board firmware (fw/src/main.c + dnn_driver.c, unchanged) on the Mac
// against the Verilated mt_top. dnn_rd/dnn_wr below drive mt_top's AXI-Lite pins, one clock at
// a time, as the Zynq's M_AXI_GP0 would. Usage: `make fw-sim VARIANT=<0|1|2>`.
//
// What this proves before the board: the firmware's register sequence, buffer packing and
// Y checks are right for this RTL, and the RESULT cycles it prints are the ones the board must
// print (CYCLES counts from CTRL.START, so the bus speed does not change it).

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include "Vmt_top.h"
#include "verilated.h"

extern "C" int fw_main(void);

static Vmt_top *top;
static uint64_t cycles;

// Clock is low between calls, so after eval() the outputs match the inputs set so far.
static void tick() {
    top->clk = 1; top->eval();
    top->clk = 0; top->eval();
    if (++cycles > 4000000000ull) { std::fprintf(stderr, "fw_host: timeout\n"); std::exit(2); }
}

extern "C" void dnn_wr(uint32_t ofs, uint32_t value) {
    top->s_axi_awaddr = ofs; top->s_axi_awvalid = 1;
    top->s_axi_wdata = value; top->s_axi_wstrb = 0xF; top->s_axi_wvalid = 1;
    top->s_axi_bready = 1;
    while (top->s_axi_awvalid || top->s_axi_wvalid) {
        top->eval();
        bool aw = top->s_axi_awvalid && top->s_axi_awready;
        bool w  = top->s_axi_wvalid && top->s_axi_wready;
        tick();
        if (aw) top->s_axi_awvalid = 0;
        if (w)  top->s_axi_wvalid = 0;
    }
    for (;;) {
        top->eval();
        bool b = top->s_axi_bvalid;
        if (b && top->s_axi_bresp != 0) { std::fprintf(stderr, "fw_host: BRESP %d at 0x%03x\n", top->s_axi_bresp, ofs); std::exit(2); }
        tick();
        if (b) break;
    }
    top->s_axi_bready = 0;
}

extern "C" uint32_t dnn_rd(uint32_t ofs) {
    top->s_axi_araddr = ofs; top->s_axi_arvalid = 1; top->s_axi_rready = 1;
    for (;;) {
        top->eval();
        bool ar = top->s_axi_arready;
        tick();
        if (ar) break;
    }
    top->s_axi_arvalid = 0;
    for (;;) {
        top->eval();
        if (top->s_axi_rvalid) {
            uint32_t d = top->s_axi_rdata;
            tick();
            top->s_axi_rready = 0;
            return d;
        }
        tick();
    }
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    top = new Vmt_top;
    top->clk = 0; top->rst_n = 0;
    top->s_axi_awvalid = 0; top->s_axi_wvalid = 0; top->s_axi_bready = 0;
    top->s_axi_arvalid = 0; top->s_axi_rready = 0;
    for (int i = 0; i < 5; i++) tick();
    top->rst_n = 1;
    tick();
    int rc = fw_main();
    std::printf("fw_host: firmware returned %d after %llu clocks\n", rc, (unsigned long long)cycles);
    top->final();
    delete top;
    return rc;
}
