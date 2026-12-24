#!/bin/sh
# Build the revue-ce4100 i686 kernel. Runs in CI or on a Linux builder, never
# on the 8 GB Mac. Produces arch/x86/boot/bzImage plus modules.
#
# Linux 3.18.140 is the last 3.x LTS, picked so the handoff from the stock
# 2.6.35 kernel's ramboot trampoline (a 2.6.35-era boot_params layout) has
# a target it understands. Modern kernels (7.x) silently fail the jump.
#
#   KVER=3.18.140 ./build.sh
#   DRIVER=/path/to/powervr_sgx/kernel ./build.sh   # drop the GPU driver in-tree
set -eu

KVER="${KVER:-3.18.140}"
KSRC="${KSRC:-linux-$KVER}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
DRIVER="${DRIVER:-}"          # powervr_sgx kernel tree, optional
TARGETS="${TARGETS:-bzImage modules}"   # CI sets TARGETS=bzImage for a quick config check

here=$(CDPATH= cd "$(dirname "$0")" && pwd)

if [ ! -d "$KSRC" ]; then
  curl -fLO "https://cdn.kernel.org/pub/linux/kernel/v3.x/linux-$KVER.tar.xz"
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

# Optional: drop the GPU driver in as an in-tree DRM driver. Note: the current
# powervr_sgx driver targets modern DRM; 3.18 DRM may be too old. See PR
# description for the state of GPU support on this port.
if [ -n "$DRIVER" ]; then
  mkdir -p drivers/gpu/drm/sgx
  cp -a "$DRIVER"/. drivers/gpu/drm/sgx/
  grep -q 'drm/sgx/Kconfig' drivers/gpu/drm/Kconfig || \
    echo 'source "drivers/gpu/drm/sgx/Kconfig"' >> drivers/gpu/drm/Kconfig
  grep -q 'drm/sgx/' drivers/gpu/drm/Makefile || \
    echo 'obj-$(CONFIG_SGX545_CE) += sgx/' >> drivers/gpu/drm/Makefile
fi

# gcc-10+ defaults to -fno-common, which trips 3.18's scripts/dtc build
# ("multiple definition of 'yylloc'") and a handful of other pre-C99-
# tentative-definition spots in the kernel. In 3.18's top Makefile
# HOSTCFLAGS is assigned with ':=' (overrides an env value), so pass the
# full host CFLAGS on the make command line to append -fcommon. Same
# for the kernel proper via KCFLAGS, which is appended to CFLAGS at use.
HOSTCFLAGS_318="-Wall -Wmissing-prototypes -Wstrict-prototypes -O2 -fomit-frame-pointer -std=gnu89 -fcommon"
export KCFLAGS="${KCFLAGS:-} -fcommon"

make ARCH=x86 HOSTCFLAGS="$HOSTCFLAGS_318" i386_defconfig
./scripts/kconfig/merge_config.sh -m .config "$here/revue_ce4100.config"
make ARCH=x86 HOSTCFLAGS="$HOSTCFLAGS_318" olddefconfig

# Log the console/early/printk-relevant bits of the final .config so a
# silent QEMU boot is diagnosable from the build log alone.
echo "=== effective .config (console/early/printk/cmdline) ==="
grep -E "^(# )?CONFIG_(SERIAL_8250|SERIAL_EARLYCON|SERIAL_CORE|EARLY_PRINTK|PRINTK|CMDLINE|VT_CONSOLE|CONSOLE_POLL|EARLYCON)\b" .config || true
echo "=== end ==="

make ARCH=x86 HOSTCFLAGS="$HOSTCFLAGS_318" -j"$JOBS" $TARGETS

echo "built: $PWD/arch/x86/boot/bzImage"
