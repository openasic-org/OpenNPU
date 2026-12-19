# Set CROSS_COMPILE to a toolchain prefix, and RUNNER to an emulator for test.
CC = $(CROSS_COMPILE)gcc
CXX = $(CROSS_COMPILE)g++
AR = $(CROSS_COMPILE)ar
CFLAGS ?= -O2 -g
CXXFLAGS ?= -O2 -g
INCLUDES := -Ihal -Idriver -Irunner -Illama_backend
STRICT := -Wall -Wextra -Werror -pedantic -pthread
LIBS := -lm -pthread
HAL := build/libopennpu_hal.a
GGML := build/libggml_opennpu.a
BACKEND := $(GGML) $(HAL)
PROGRAMS := build/opennpu-run build/opennpu-chain build/opennpu-llama
TESTS := $(addprefix build/test_,opennpu_hal opennpu_power opennpu_runner \
         opennpu_mem ggml_opennpu cpp17_consumer)
FIXTURES := llama_backend/fixtures
MOCK := OPENNPU_MOCK=1 OPENNPU_INA226_ROOT=
vpath %.c hal runner driver llama_backend
vpath %.cpp llama_backend

.PHONY: all tests test driver zcu102 clean FORCE
all: $(HAL) $(GGML) $(PROGRAMS)
zcu102: all driver
tests: all $(TESTS)

# Keep cross builds and native builds distinct even when switching in place.
build/.config: FORCE
	@mkdir -p build
	@printf '%s\n' '$(CC) $(CXX) $(AR)' '$(CPPFLAGS) $(CFLAGS) $(CXXFLAGS)' \
		'$(LDFLAGS) $(LDLIBS)' > $@.new
	@cmp -s $@.new $@ && rm -f $@.new || mv -f $@.new $@

build/%.o: %.c Makefile build/.config
	$(CC) $(CPPFLAGS) $(INCLUDES) $(CFLAGS) -std=c11 $(STRICT) -MMD -MP -c $< -o $@
build/%.o: %.cpp Makefile build/.config
	$(CXX) $(CPPFLAGS) $(INCLUDES) $(CXXFLAGS) -std=c++17 $(STRICT) -MMD -MP -c $< -o $@
-include $(wildcard build/*.d)

# Include the public runner API so static consumers only need the two archives.
$(HAL): build/opennpu_hal.o build/opennpu_power.o build/opennpu_runner.o
$(GGML): build/ggml_opennpu.o
$(HAL) $(GGML):
	$(AR) rcs $@ $^

build/opennpu-run: build/opennpu_run.o $(HAL)
build/opennpu-chain: build/opennpu_chain.o $(HAL)
build/opennpu-llama: build/opennpu_llama_cli.o $(BACKEND)
build/test_opennpu_mem: build/test_opennpu_mem.o
build/test_opennpu_hal: build/test_opennpu_hal.o $(HAL)
build/test_opennpu_power: build/test_opennpu_power.o $(HAL)
build/test_opennpu_runner: build/test_opennpu_runner.o $(HAL)
build/test_ggml_opennpu: build/test_ggml_opennpu.o $(BACKEND)
build/test_cpp17_consumer: build/test_cpp17_consumer.o $(BACKEND)
build/test_cpp17_consumer: LINKER = $(CXX)
LINKER = $(CC)
$(PROGRAMS) $(TESTS):
	$(LINKER) $(LDFLAGS) $^ $(LDLIBS) $(LIBS) -o $@

test: tests
	$(RUNNER) build/test_opennpu_mem
	$(RUNNER) build/test_opennpu_hal
	$(RUNNER) build/test_opennpu_power "$${TMPDIR:-build}"
	$(RUNNER) build/test_opennpu_runner "$${TMPDIR:-build}"
	$(MOCK) $(RUNNER) build/test_ggml_opennpu $(FIXTURES)
	$(MOCK) $(RUNNER) build/test_cpp17_consumer
	@set -e; for cli in $(filter-out build/opennpu-llama,$(PROGRAMS)); do \
		$(RUNNER) $$cli verify-mmu-id --mock; \
		$(RUNNER) $$cli selftest-segmmu --mock; \
	done
	@set -e; for fixture in $(FIXTURES)/q4_0_*; do \
		for mode in '--bind-only' '--once' '--tokens 1' '--tokens 8'; do \
			$(MOCK) $(RUNNER) build/opennpu-llama --mock --quiet --fixture "$$fixture" $$mode; \
		done; \
	done

driver:
	$(MAKE) -C driver

clean:
	$(RM) -r build
	$(MAKE) -C driver clean
