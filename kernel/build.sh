#!/bin/sh
# Build the revue-ce4100 i686 kernel. Runs in CI or on a Linux builder, never
# on the 8 GB Mac. Produces arch/x86/boot/bzImage plus modules.
#
# Linux 4.14.336 (last 4.14 LTS). 3.18 kept miscompiling under GCC 11 and
# the resulting bzImage booted silently both on QEMU -M pc and on the Revue
# after a clean ramboot handoff. 4.14 still carries X86_INTEL_CE, the CE4100
# UART/IO-APIC glue, and the e1000 CE4100 mac_type, so the ramboot target
# surface is preserved; it also builds clean on modern toolchains.
#
#   KVER=4.14.336 ./build.sh
#   DRIVER=/path/to/powervr_sgx/kernel ./build.sh   # drop the GPU driver in-tree
set -eu

KVER="${KVER:-4.14.336}"
KSRC="${KSRC:-linux-$KVER}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
DRIVER="${DRIVER:-}"          # powervr_sgx kernel tree, optional
TARGETS="${TARGETS:-bzImage modules}"   # CI sets TARGETS=bzImage for a quick config check

here=$(CDPATH= cd "$(dirname "$0")" && pwd)

# Pick the kernel.org v-series folder from the major version.
case "$KVER" in
  3.*) KSERIES=v3.x ;;
  4.*) KSERIES=v4.x ;;
  5.*) KSERIES=v5.x ;;
  6.*) KSERIES=v6.x ;;
  *)   echo "unknown kernel series for $KVER" >&2; exit 1 ;;
esac

if [ ! -d "$KSRC" ]; then
  curl -fLO "https://cdn.kernel.org/pub/linux/kernel/$KSERIES/linux-$KVER.tar.xz"
  tar xf "linux-$KVER.tar.xz"
fi
cd "$KSRC"

# Apply any carried patches (0010-00NN) before the config step.
if [ -d "$here/patches" ]; then
  for p in "$here"/patches/*.patch; do
    [ -f "$p" ] || continue
    echo "applying $(basename "$p")"
    patch -p1 -F0 < "$p"
  done
fi

# Optional: drop the GPU driver in as an in-tree DRM driver. Note: powervr_sgx
# targets modern DRM; 4.14's DRM core may still be too old. See PR description.
if [ -n "$DRIVER" ]; then
  mkdir -p drivers/gpu/drm/sgx
  cp -a "$DRIVER"/. drivers/gpu/drm/sgx/
  grep -q 'drm/sgx/Kconfig' drivers/gpu/drm/Kconfig || \
    echo 'source "drivers/gpu/drm/sgx/Kconfig"' >> drivers/gpu/drm/Kconfig
  grep -q 'drm/sgx/' drivers/gpu/drm/Makefile || \
    echo 'obj-$(CONFIG_SGX545_CE) += sgx/' >> drivers/gpu/drm/Makefile
fi

# Never build the kernel with -fcommon: x86's linker script has no
# *(COMMON), so COMMON symbols land after __bss_stop and head_32.S never
# zeroes them (they keep decompressor leftovers, and the kernel dies
# before any console). The bss check after the build enforces this.

make ARCH=x86 i386_defconfig
./scripts/kconfig/merge_config.sh -m .config "$here/revue_ce4100.config"
# REVUE_PROBE=1: hardware-only bisect build (patch 0012). Spins forever on
# a box without the CE4100 UART, so never use it for QEMU.
if [ "${REVUE_PROBE:-0}" = 1 ]; then
  echo "CONFIG_REVUE_EARLY_UART_PROBE=y" > probe.config
  ./scripts/kconfig/merge_config.sh -m .config probe.config
fi
make ARCH=x86 olddefconfig

# Log the console/early/printk-relevant bits of the final .config so a
# silent QEMU boot is diagnosable from the build log alone.
echo "=== effective .config (console/early/printk/cmdline) ==="
grep -E "^(# )?CONFIG_(SERIAL_8250|SERIAL_EARLYCON|SERIAL_CORE|EARLY_PRINTK|PRINTK|CMDLINE|VT_CONSOLE|CONSOLE_POLL|EARLYCON|RELOCATABLE|RANDOMIZE_BASE|PHYSICAL_START|PHYSICAL_ALIGN|PARAVIRT|HYPERVISOR_GUEST|X86_PAE|HIGHMEM4G|HIGHMEM64G|VMSPLIT_[0-9A-Z_]+|PAGE_OFFSET|X86_INTEL_CE|REVUE_EARLY_UART_PROBE|CC_STACKPROTECTOR[A-Z_]*|RETPOLINE|KERNEL_[A-Z0-9]+)\b" .config || true
echo "=== end ==="

make ARCH=x86 -j"$JOBS" $TARGETS

# Every .bss symbol must lie inside [__bss_start, __bss_stop), the range
# head_32.S clears; only .brk may follow.
awk '
  $3 == "__bss_stop" { stop = $1 }
  $3 == "__brk_base" { brk = $1 }
  { a[NR] = $1; t[NR] = $2; n[NR] = $3 }
  END {
    bad = 0
    for (i = 1; i <= NR; i++)
      if (t[i] ~ /^[bB]$/ && n[i] != "__bss_stop" && a[i] >= stop && a[i] < brk) {
        if (bad < 10) print "uncleared bss: " a[i] " " n[i]
        bad++
      }
    if (bad) { print bad " symbols past __bss_stop"; exit 1 }
  }' System.map

echo "built: $PWD/arch/x86/boot/bzImage"
