.PHONY: build test sim sim-160m driver docs clean help

PYTHON ?= python3
VERILATOR ?= verilator

help:
	@echo "OpenNPU v1.0 Top-Level Targets:"
	@echo "  make build    - Build C11/C++17 HAL, runners, and ggml backend (runtime/build/)"
	@echo "  make driver   - Build Linux kernel module opennpu_mem.ko (requires kernel headers)"
	@echo "  make sim      - Build Verilator RTL simulator for frozen 140 MHz RTL (rtl/sim/)"
	@echo "  make sim-160m - Build Verilator RTL simulator for 160 MHz RTL (rtl_160m/sim/)"
	@echo "  make test     - Run C runtime tests and Python unit/release test suite"
	@echo "  make docs     - Rebuild leaderboard data and verify docs/ static site locally"
	@echo "  make clean    - Remove local build artifacts"

build:
	$(MAKE) -C runtime

driver:
	$(MAKE) -C runtime driver

sim:
	@command -v "$(VERILATOR)" >/dev/null || { echo "Install Verilator with --timing support or set VERILATOR=/path/to/verilator (docs/simulation.md)." >&2; exit 1; }
	$(MAKE) -C rtl/sim

sim-160m:
	@command -v "$(VERILATOR)" >/dev/null || { echo "Install Verilator with --timing support or set VERILATOR=/path/to/verilator (docs/simulation.md)." >&2; exit 1; }
	$(MAKE) -C rtl_160m/sim

test: build
	$(MAKE) -C runtime test
	PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$$PWD/python$${PYTHONPATH:+:$$PYTHONPATH}" OPENNPU_ROOT="$$PWD" $(PYTHON) -B -m unittest discover -s tests -t . -v

docs:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -B benchmarks/build_leaderboard.py --check
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -B tests/release/test_docs_site.py

clean:
	$(MAKE) -C runtime clean
	$(MAKE) -C rtl/sim clean 2>/dev/null || true
	$(MAKE) -C rtl_160m/sim clean 2>/dev/null || true
