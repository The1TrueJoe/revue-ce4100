# Out-of-tree build of ramboot.ko against the STOCK 2.6.35 kernel tree.
# Not built on the Mac. The tree must be configured with the stock .config and
# `make modules_prepare` first.
#
#   make KSRC=/path/to/gtv-2.6.35
#
# relocate_kernel_32.S is taken verbatim from that tree (proven code).
KSRC ?=
PWD  := $(shell pwd)

ifeq ($(KSRC),)
$(error set KSRC to the stock 2.6.35 i386 kernel source tree)
endif

all: relocate_kernel_32.S
	$(MAKE) -C $(KSRC) M=$(PWD) ARCH=x86 modules

# Lift the relocate stub from the matching tree rather than reimplement it.
relocate_kernel_32.S:
	cp $(KSRC)/arch/x86/kernel/relocate_kernel_32.S $(PWD)/relocate_kernel_32.S

clean:
	-$(MAKE) -C $(KSRC) M=$(PWD) clean
	rm -f relocate_kernel_32.S
