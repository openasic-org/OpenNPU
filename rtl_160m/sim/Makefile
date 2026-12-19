# OpenNPU core simulator. Use a separate BUILD directory per parameter set.
VERILATOR ?= verilator
PYTHON ?= python3
JOBS ?= 4
BUILD ?= build
MEM_WORDS ?= 2097152
MAX_CYCLES ?= 20000000
FIXTURES ?= ../../fpga/zcu102/fixtures
RTL := $(foreach dir,top control dma memory pe vpu arith,$(wildcard ../$(dir)/*.sv))
HEADERS := $(wildcard ../vpu/luts/*.svh)
TB := tb_opennpu_top.sv
FLAGS := --timing --top-module tb_opennpu_top -I../vpu/luts \
         -GMEM_WORDS=$(MEM_WORDS) -GMAX_CYCLES=$(MAX_CYCLES) --Mdir $(abspath $(BUILD))
# Some packaged GNU builds leave the precompiled-header include option blank.
VERILATED_MK := $(shell $(VERILATOR) --getenv VERILATOR_ROOT)/include/verilated.mk
ifeq ($(shell grep -Ec '^CFG_CXXFLAGS_PCH_I[[:space:]]*=[[:space:]]*$$' "$(VERILATED_MK)"),1)
BUILD_FLAGS ?= -MAKEFLAGS CFG_CXXFLAGS_PCH_I=-include
endif
SIM := $(BUILD)/opennpu_sim
export TMPDIR := $(abspath $(BUILD))/tmp

.PHONY: all lint sim smoke run
all: sim
sim: $(SIM)

$(BUILD)/tmp:
	mkdir -p "$@"

lint: | $(BUILD)/tmp
	$(VERILATOR) --lint-only $(FLAGS) $(RTL) $(TB)

$(SIM): $(RTL) $(HEADERS) $(TB) Makefile | $(BUILD)/tmp
	$(VERILATOR) --binary -j $(JOBS) $(BUILD_FLAGS) $(FLAGS) $(RTL) $(TB) -o opennpu_sim

smoke: $(SIM)
	$(PYTHON) -B opennpu_smoke.py "$(SIM)" "$(FIXTURES)/smoke_ro_guard" "$(FIXTURES)/smoke_high_ddr_stitch"

run: $(SIM)
	"$(SIM)" $(ARGS)
