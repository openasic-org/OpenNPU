.PHONY: build test sim driver docs clean help

PYTHON ?= python3
VERILATOR ?= verilator

help:
	@echo "OpenNPU v1.0 Top-Level Targets:"
	@echo "  make build   - Build C11/C++17 HAL, runners, and ggml backend (runtime/build/)"
	@echo "  make driver  - Build Linux kernel module opennpu_mem.ko (requires kernel headers)"
	@echo "  make sim     - Build Verilator RTL simulator (rtl/sim/)"
	@echo "  make test    - Run C runtime tests and Python unit/release test suite"
	@echo "  make docs    - Rebuild leaderboard data and verify docs/ static site locally"
	@echo "  make clean   - Remove local build artifacts"

build:
	$(MAKE) -C runtime

driver:
	$(MAKE) -C runtime driver

sim:
	@command -v "$(VERILATOR)" >/dev/null || { echo "Install Verilator with --timing support or set VERILATOR=/path/to/verilator (docs/simulation.md)." >&2; exit 1; }
	$(MAKE) -C rtl/sim

test: build
	$(MAKE) -C runtime test
	PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$$PWD/python$${PYTHONPATH:+:$$PYTHONPATH}" OPENNPU_ROOT="$$PWD" $(PYTHON) -B -m unittest discover -s tests -t . -v

docs:
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -B benchmarks/build_leaderboard.py --check
	PYTHONDONTWRITEBYTECODE=1 $(PYTHON) -B tests/release/test_docs_site.py

clean:
	$(MAKE) -C runtime clean
	$(MAKE) -C rtl/sim clean 2>/dev/null || true
