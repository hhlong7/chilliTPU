// fw_host.cpp - runs the board firmware (fw/src/main.c + dnn_driver.c, unchanged) on the Mac
// against the Verilated mt_top. dnn_rd/dnn_wr below drive mt_top's AXI-Lite pins, one clock at
// a time, as the Zynq's M_AXI_GP0 would. Usage: `make fw-sim VARIANT=<0|1|2>`.
//
// What this proves before the board: the firmware's register sequence, buffer packing and
// Y checks are right for this RTL, and the RESULT cycles it prints are the ones the board must
// print (CYCLES counts from CTRL.START, so the bus speed does not change it).
//
// Two more modes, for the JTAG-to-AXI fallback (scripts/gen_jtag_tcl.py):
//   +record=<file>   run the firmware and write every bus access to <file>:
//                      W <addr> <data>      write
//                      R <addr> <data> [<mask>]  read, with the value the RTL returned; with a
//                                           mask, only those bits must match (STATUS's slice
//                                           counts are live values, so they are masked out)
//                      P <addr> <mask>      reads of <addr> repeated until (value & mask) != 0
//                      M <text>             a line the firmware printed, in order
//   +replay=<file>   no firmware: run <file> against the RTL with random idle clocks between
//                    accesses (a slow bus, like JTAG), check every R value, print the M lines.
//                    0 mismatches = the file does not depend on bus timing.

#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include "Vmt_top.h"
#include "verilated.h"
#include "dnn_regs.h"

extern "C" int fw_main(void);

static Vmt_top *top;
static uint64_t cycles;
static FILE *rec;                 // +record file, or null
static uint32_t poll_addr = ~0u;  // address of the STATUS poll in progress (record mode)

static const uint32_t STATUS_ADDR = DNN_STATUS_ADDR, STATUS_DONE_MASK = DNN_STATUS_DONE_MASK;
static const uint32_t STATUS_STABLE = ~(DNN_STATUS_COUNT_A_MASK | DNN_STATUS_COUNT_B_MASK);

static void record_read(uint32_t ofs, uint32_t d) {
    if (ofs == STATUS_ADDR) std::fprintf(rec, "R %03x %08x %08x\n", ofs, d & STATUS_STABLE, STATUS_STABLE);
    else                    std::fprintf(rec, "R %03x %08x\n", ofs, d);
}

// Clock is low between calls, so after eval() the outputs match the inputs set so far.
static void tick() {
    top->clk = 1; top->eval();
    top->clk = 0; top->eval();
    if (++cycles > 4000000000ull) { std::fprintf(stderr, "fw_host: timeout\n"); std::exit(2); }
}

static void bus_wr(uint32_t ofs, uint32_t value) {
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

static uint32_t bus_rd(uint32_t ofs) {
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

// ---------------------------------------------------------------- the firmware's bus and printf
extern "C" void dnn_wr(uint32_t ofs, uint32_t value) {
    poll_addr = ~0u;
    if (rec) std::fprintf(rec, "W %03x %08x\n", ofs, value);
    bus_wr(ofs, value);
}

extern "C" uint32_t dnn_rd(uint32_t ofs) {
    uint32_t d = bus_rd(ofs);
    if (rec) {
        // dnn_run polls STATUS after CTRL.START: one P line instead of a timing-dependent count
        if (ofs == STATUS_ADDR && !(d & STATUS_DONE_MASK)) {
            if (poll_addr != ofs) std::fprintf(rec, "P %03x %08x\n", ofs, STATUS_DONE_MASK);
            poll_addr = ofs;
        } else if (ofs == STATUS_ADDR && poll_addr == ofs) {
            record_read(ofs, d);                            // the read that saw DONE
            poll_addr = ~0u;
        } else {
            record_read(ofs, d);
            poll_addr = ~0u;
        }
    }
    return d;
}

extern "C" int fw_print(const char *fmt, ...) {
    char line[512];
    va_list ap;
    va_start(ap, fmt);
    int n = std::vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    std::fputs(line, stdout);
    if (rec) {
        std::string s(line);
        size_t a = 0;
        while (a < s.size()) {                               // one M line per printed line
            size_t b = s.find('\n', a);
            std::string part = s.substr(a, b == std::string::npos ? std::string::npos : b - a);
            while (!part.empty() && (part.back() == '\r')) part.pop_back();
            if (!part.empty()) std::fprintf(rec, "M %s\n", part.c_str());
            if (b == std::string::npos) break;
            a = b + 1;
        }
    }
    return n;
}

// ---------------------------------------------------------------- replay
static int replay(const char *path) {
    FILE *f = std::fopen(path, "r");
    if (!f) { std::fprintf(stderr, "fw_host: cannot open %s\n", path); return 2; }
    char line[600];
    unsigned long n = 0, mismatches = 0;
    srand(12345);
    while (std::fgets(line, sizeof line, f)) {
        char kind = line[0];
        if (kind == '\n' || kind == 0) continue;
        for (int i = rand() % 8; i > 0; i--) tick();          // a slower, irregular bus
        if (kind == 'M') {
            std::fputs(line[1] == ' ' ? line + 2 : line + 1, stdout);
            continue;
        }
        unsigned a, d, mask = 0xFFFFFFFFu;
        if (std::sscanf(line + 1, "%x %x %x", &a, &d, &mask) < 2) { std::fprintf(stderr, "fw_host: bad line in %s: %s", path, line); return 2; }
        n++;
        if (kind == 'W') bus_wr(a, d);
        else if (kind == 'R') {
            uint32_t got = bus_rd(a);
            if ((got & mask) != (d & mask) && mismatches++ < 10)
                std::printf("fw_host: replay mismatch at access %lu: read 0x%03x = %08x, recorded %08x (mask %08x)\n", n, a, got, d, mask);
        } else if (kind == 'P') {
            while (!(bus_rd(a) & d)) for (int i = rand() % 50; i > 0; i--) tick();
        } else { std::fprintf(stderr, "fw_host: unknown line kind '%c'\n", kind); return 2; }
    }
    std::fclose(f);
    std::printf("fw_host: replayed %lu accesses, %lu mismatches\n", n, mismatches);
    return mismatches ? 1 : 0;
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    const char *rec_path = Verilated::commandArgsPlusMatch("record=");
    const char *rep_path = Verilated::commandArgsPlusMatch("replay=");
    std::string rec_file = rec_path && *rec_path ? std::string(rec_path).substr(std::strlen("+record=")) : "";
    std::string rep_file = rep_path && *rep_path ? std::string(rep_path).substr(std::strlen("+replay=")) : "";

    top = new Vmt_top;
    top->clk = 0; top->rst_n = 0;
    top->s_axi_awvalid = 0; top->s_axi_wvalid = 0; top->s_axi_bready = 0;
    top->s_axi_arvalid = 0; top->s_axi_rready = 0;
    for (int i = 0; i < 5; i++) tick();
    top->rst_n = 1;
    tick();

    int rc;
    if (!rep_file.empty()) {
        rc = replay(rep_file.c_str());
    } else {
        if (!rec_file.empty() && !(rec = std::fopen(rec_file.c_str(), "w"))) {
            std::fprintf(stderr, "fw_host: cannot write %s\n", rec_file.c_str());
            return 2;
        }
        rc = fw_main();
        if (rec) std::fclose(rec);
    }
    std::printf("fw_host: %s returned %d after %llu clocks\n", rep_file.empty() ? "firmware" : "replay",
                rc, (unsigned long long)cycles);
    top->final();
    delete top;
    return rc;
}
