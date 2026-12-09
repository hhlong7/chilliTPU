# chilliTPU top-level Makefile.  `make help` lists the targets.

SHELL := /bin/bash

# ---------------------------------------------------------------- tools
PYTHON    ?= python3
VERILATOR ?= verilator
UVM_HOME  ?= third_party/uvm-core/src

# ---------------------------------------------------------------- testbenches
# TBS: envs in the regression (`make sim`). Add an env here once its first test passes.
TBS ?= smoke pe bram_sdp accum_mem skew_buf deskew_buf out_stage systolic_array two_tenant datapath tile_ctrl dnn_core axil_regs mt_core mt_top
# TB: run a single env, e.g. `make sim TB=pe`
TB  ?=
ALL_TBS := $(patsubst tb/%/files.f,%,$(wildcard tb/*/files.f))
RUN_TBS := $(if $(TB),$(TB),$(TBS))

UVM_DEFS := +define+UVM_NO_DPI +define+UVM_REPORT_DISABLE_FILE_LINE
# -Werror-USERERROR: an elaboration $error (bad ROWS, SLICE_COLS, ...) must stop the build.
VFLAGS   := --binary --timing --assert -j 0 -Wno-fatal -Wno-lint -Wno-style -Werror-USERERROR \
            $(UVM_DEFS) +incdir+$(UVM_HOME) +incdir+tb/common
# Source files listed in a files.f (comments and +options stripped), used as make dependencies
tb_srcs = $(shell sed -e 's://.*::' -e 's:\#.*::' tb/$(1)/files.f | grep -v '^+' | xargs)

# ---------------------------------------------------------------- RTL lint
REGS_PKG := rtl/pkg/dnn_regs_pkg.sv
RTL_PKG  := rtl/pkg/dnn_pkg.sv $(REGS_PKG)
RTL_SRCS := $(filter-out $(RTL_PKG),$(wildcard rtl/*.sv))
# UNUSED* waivers are only for the skeleton stubs; remove them once modules are implemented.
LINT_FLAGS ?= -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM

.PHONY: help hooks vectors regs train test-py sim sim-xsim lint bitstream fw fw-vectors fw-sim jtag-tcl presynth pc-bundle sim-size report clean

help:
	@echo "make hooks            install git hooks (blocks direct pushes to main); run once per clone"
	@echo "make vectors          generate .hex test vectors incl. LeNet layers (make sim does this when needed)"
	@echo "make regs             generate register files from spec/regmap.yaml"
	@echo "make train MODEL=m    train + quantize + INT8 accuracy (m = lenet5, mnist-fc, cifar-cnn; needs torch)"
	@echo "make test-py          run the Python unit tests and cyclemodel self-tests"
	@echo "make sim              run the UVM regression in Verilator (envs in TBS: $(TBS))"
	@echo "make sim TB=<name>    run one env, e.g. make sim TB=smoke"
	@echo "make sim-xsim TB=<n>  run one env in xsim (Vivado PC, needs bash)"
	@echo "make lint             Verilator lint of every RTL module"
	@echo "make sim-size N=8     dnn_core tests at an N x N array (size sweep; 12 is the design)"
	@echo "make bitstream        (Vivado PC) build.tcl -tclargs m2|paper|ours: bitstream + XSA per variant"
	@echo "make fw               (Vivado PC) build the Vitis app"
	@echo "make fw-vectors       write fw/src/vectors_lenet.h (LeNet-5 as C arrays) for the firmware"
	@echo "make fw-sim VARIANT=v run the board firmware against Verilated mt_top (v = 0 M2, 1 paper, 2 ours)"
	@echo "make presynth        ESTIMATED resources of dnn_core, m2, paper, ours (sv2v + Yosys, no Vivado)"
	@echo "make jtag-tcl        JTAG fallback: xsdb scripts fpga/jtag/<design>.tcl from fw-sim, checked with tclsh"
	@echo "make pc-bundle       build/pc_bundle.tar.gz: generated files the Vivado PC needs (docs/board-runbook.md)"
	@echo "make report           build tables/plots from results (sw/py/analyze.py)"
	@echo "make clean            remove build/ and vectors/"
	@echo "envs with a files.f:  $(ALL_TBS)"

hooks:
	git config core.hooksPath scripts/hooks
	@echo "git hooks installed from scripts/hooks"

# LENET: committed quantized LeNet-5 (sw/fixtures/lenet5) -> vectors/net_lenet5, batch 1
LENET ?= sw/fixtures/lenet5
vectors:
	$(PYTHON) sw/py/vecgen.py --model-dir $(LENET) --images $(LENET)/test_images.npz --n-images 1
	@touch $(VEC_STAMP)

# `make sim` regenerates the vectors when they are missing or older than their sources.
VEC_STAMP := vectors/.stamp
$(VEC_STAMP): sw/py/vecgen.py sw/py/golden.py sw/py/spec.py $(wildcard $(LENET)/*)
	@$(MAKE) --no-print-directory vectors

regs: $(REGS_PKG)

# Generated (gitignored): rebuilt whenever the register map or the generator changes.
# One run writes all three outputs; the SV package stands for them (make 3.81 has no grouped targets).
$(REGS_PKG): spec/regmap.yaml scripts/gen_regs.py
	$(PYTHON) scripts/gen_regs.py

MODEL ?= lenet5
train:
	$(PYTHON) sw/py/train.py --model $(MODEL)

test-py:
	$(PYTHON) -m unittest discover -s sw/py
	$(PYTHON) sw/py/cyclemodel.py --selftest

# ---- Verilator: one build rule per env
define TB_RULE
build/$(1)/simv: tb/$(1)/files.f $(call tb_srcs,$(1)) $(wildcard tb/common/*)
	@mkdir -p build/$(1)
	@echo "== building $(1) (UVM build takes ~45 s)"
	@$(VERILATOR) $(VFLAGS) $(UVM_HOME)/uvm_pkg.sv -f tb/$(1)/files.f \
	   --top-module tb_top -Mdir build/$(1)/obj -o ../simv > build/$(1)/build.log 2>&1 \
	   || { grep -E '%Error' build/$(1)/build.log | head -20; echo "BUILD FAILED: $(1) (see build/$(1)/build.log)"; exit 1; }
endef
$(foreach t,$(ALL_TBS),$(eval $(call TB_RULE,$(t))))

sim: $(VEC_STAMP) $(foreach t,$(RUN_TBS),build/$(t)/simv)
	@status=0; for t in $(RUN_TBS); do scripts/run_tests.sh $$t build/$$t/simv verilator || status=1; done; \
	 if [ $$status -eq 0 ]; then echo "== SIM PASS"; else echo "== SIM FAIL"; fi; exit $$status

# Array size sweep (M5): dnn_core at N x N, same tests as tb/dnn_core/tests.txt, bit exact
# against the same golden vectors. Build and logs in build/dnn_core_<N>x<N>/. mt_core stays 12x12.
sim-size: $(VEC_STAMP)
	@test -n "$(N)" || { echo "usage: make sim-size N=8"; exit 2; }
	@mkdir -p build/dnn_core_$(N)x$(N)
	@echo "== building dnn_core at $(N)x$(N)"
	@$(VERILATOR) $(VFLAGS) +define+DNN_ROWS=$(N) +define+DNN_COLS=$(N) $(UVM_HOME)/uvm_pkg.sv \
	   -f tb/dnn_core/files.f --top-module tb_top -Mdir build/dnn_core_$(N)x$(N)/obj -o ../simv \
	   > build/dnn_core_$(N)x$(N)/build.log 2>&1 \
	   || { grep -E '%Error' build/dnn_core_$(N)x$(N)/build.log | head -20; echo "BUILD FAILED"; exit 1; }
	@LOGDIR=build/dnn_core_$(N)x$(N) scripts/run_tests.sh dnn_core build/dnn_core_$(N)x$(N)/simv verilator

# ---- xsim (Vivado PC). Not yet tested: confirm in Milestone 0.
sim-xsim:
	@test -n "$(TB)" || { echo "usage: make sim-xsim TB=<name>"; exit 1; }
	@mkdir -p build/$(TB)/xsim
	cd build/$(TB)/xsim && xvlog -sv -i ../../../$(UVM_HOME) -i ../../../tb/common \
	   -d UVM_NO_DPI -d UVM_REPORT_DISABLE_FILE_LINE ../../../$(UVM_HOME)/uvm_pkg.sv \
	   $(addprefix ../../../,$(call tb_srcs,$(TB))) \
	 && xelab tb_top -s simv -timescale 1ns/1ps
	scripts/run_tests.sh $(TB) simv xsim

lint: $(REGS_PKG)
	@status=0; for f in $(RTL_SRCS); do \
	   $(VERILATOR) --lint-only --quiet $(LINT_FLAGS) -y rtl +libext+.sv $(RTL_PKG) $$f --top-module $$(basename $$f .sv) \
	     && echo "lint ok   $$f" || { echo "lint FAIL $$f"; status=1; }; \
	 done; exit $$status

bitstream:
	@echo "Run on the Vivado PC, once per variant:  vivado -mode batch -source fpga/build.tcl -tclargs <m2|paper|ours>"

fw:
	@echo "Run on the Vivado PC:  build fw/ in Vitis from the XSA (see fw/README.md)"

# ---------------------------------------------------------------- firmware on the Mac
FW_VEC := fw/src/vectors_lenet.h
fw-vectors: $(FW_VEC)
$(FW_VEC): $(VEC_STAMP) scripts/export_fw_vectors.py
	$(PYTHON) scripts/export_fw_vectors.py

# The firmware (unchanged C) runs against the RTL; fw/sim/fw_host.cpp drives the AXI-Lite pins.
VARIANT ?= 2
CC      ?= cc
FW_SIM  := build/fw_sim_$(VARIANT)
FW_RTL   = $(shell grep '^rtl/' tb/mt_top/files.f)
fw-sim: $(REGS_PKG) $(FW_VEC)
	@mkdir -p $(FW_SIM)
	$(CC) -O2 -std=c11 -Wall -Wextra -Werror -DDNN_HOST_SIM -Dmain=fw_main -Ifw/src -c fw/src/main.c -o $(FW_SIM)/fw_main.o
	$(CC) -O2 -std=c11 -Wall -Wextra -Werror -DDNN_HOST_SIM -Ifw/src -c fw/src/dnn_driver.c -o $(FW_SIM)/fw_driver.o
	$(VERILATOR) --cc --exe --build -O2 -j 0 -Wno-fatal -Wno-lint -Wno-style --quiet \
	  --top-module mt_top -GVARIANT=$(VARIANT) --Mdir $(FW_SIM)/obj $(FW_RTL) fw/sim/fw_host.cpp -CFLAGS -I$(abspath fw/src) \
	  -LDFLAGS "$(abspath $(FW_SIM)/fw_main.o) $(abspath $(FW_SIM)/fw_driver.o)" -o fw_host >/dev/null
	$(FW_SIM)/obj/fw_host +record=$(FW_SIM)/bus.txt | tee $(FW_SIM)/uart.log

# JTAG fallback (if Vitis blocks the board run): xsdb replays the firmware's recorded bus
# traffic through the PS (`xsdb fpga/jtag/<design>.tcl`, normal bitstream). Each script is
# checked here with tclsh and stub mwr/mrd that return the recorded reads (scripts/jtag_stub/).
JTAG_DESIGNS := 0:m2 1:paper 2:ours
jtag-tcl:
	@mkdir -p fpga/jtag
	@set -e; for dv in $(JTAG_DESIGNS); do v=$${dv%%:*}; d=$${dv#*:}; \
	  $(MAKE) --no-print-directory fw-sim VARIANT=$$v > build/fw_sim_$$v.out 2>&1 || { tail -20 build/fw_sim_$$v.out; exit 1; }; \
	  $(PYTHON) scripts/gen_jtag_tcl.py build/fw_sim_$$v/bus.txt fpga/jtag/$$d.tcl --design $$d; \
	  awk '$$1=="R"||$$1=="P"{print $$3}' build/fw_sim_$$v/bus.txt > build/fw_sim_$$v/reads.txt; \
	  tclsh scripts/jtag_stub/run.tcl fpga/jtag/$$d.tcl build/fw_sim_$$v/reads.txt | grep -E "board|stub:"; \
	done
	$(PYTHON) scripts/gen_jtag_tcl.py build/fw_sim_2/bus.txt fpga/jtag/ours_short.tcl --design ours --results 2
	@tclsh scripts/jtag_stub/run.tcl fpga/jtag/ours_short.tcl build/fw_sim_2/reads.txt | grep -E "board"

# Everything generated that the Vivado PC needs but git does not carry: the register package
# and header, the LeNet-5 vectors for the firmware, the JTAG fallback scripts. Unpack at the
# repo root on the PC: tar -xzf pc_bundle.tar.gz (docs/board-runbook.md).
PC_FILES := $(REGS_PKG) fw/src/dnn_regs.h $(FW_VEC) fpga/jtag
pc-bundle: $(REGS_PKG) $(FW_VEC) jtag-tcl
	COPYFILE_DISABLE=1 tar -czf build/pc_bundle.tar.gz $(PC_FILES)   # no macOS ._ files
	@ls -lh build/pc_bundle.tar.gz
	@echo "pc-bundle: generated at commit $(shell git rev-parse --short HEAD)"

# ESTIMATED area on the Mac; Vivado's reports are the real numbers (fpga/build/<design>/).
presynth: $(REGS_PKG)
	@rc=0; \
	$(PYTHON) scripts/presynth.py dnn_core --name dnn_core || rc=1; \
	$(PYTHON) scripts/presynth.py mt_top VARIANT=0 --name m2 || rc=1; \
	$(PYTHON) scripts/presynth.py mt_top VARIANT=1 --name paper || rc=1; \
	$(PYTHON) scripts/presynth.py mt_top VARIANT=2 --name ours || rc=1; \
	exit $$rc

report:
	$(PYTHON) sw/py/analyze.py

clean:
	rm -rf build vectors
