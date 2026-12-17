# SPDX-License-Identifier: GPL-2.0-only
obj-m := opennpu_mem.o

ifeq ($(KERNELRELEASE),)
KDIR ?= /lib/modules/$(shell uname -r)/build

.PHONY: all clean test
all:
	$(MAKE) -C "$(KDIR)" M="$(CURDIR)" modules

test:
	$(MAKE) -C .. build/test_opennpu_mem
	$(RUNNER) ../build/test_opennpu_mem

# Allow source-only systems to clean without installed kernel headers.
clean:
	$(RM) opennpu_mem.o opennpu_mem.ko opennpu_mem.mod \
		opennpu_mem.mod.c opennpu_mem.mod.o Module.symvers modules.order \
		.opennpu_mem.*.cmd .Module.symvers.cmd .modules.order.cmd .module-common.o ..module-common.o.cmd
endif
