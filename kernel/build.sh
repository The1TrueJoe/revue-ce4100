#!/bin/sh
# Build the revue-ce4100 i686 kernel. Runs in CI or on a Linux builder, never
# on the 8 GB Mac. Produces arch/x86/boot/bzImage plus modules.
#
#   KVER=7.1.8 ./build.sh
#   DRIVER=/path/to/powervr_sgx/kernel ./build.sh   # drop the GPU driver in-tree
set -eu

KVER="${KVER:-7.1.8}"
KSRC="${KSRC:-linux-$KVER}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
DRIVER="${DRIVER:-}"          # powervr_sgx kernel tree, optional
TARGETS="${TARGETS:-bzImage modules}"   # CI sets TARGETS=bzImage for a quick config check

here=$(CDPATH= cd "$(dirname "$0")" && pwd)

if [ ! -d "$KSRC" ]; then
  curl -fLO "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-$KVER.tar.xz"
  tar xf "linux-$KVER.tar.xz"
fi
cd "$KSRC"

# Apply openHC-carried e1000 CE4100 phylink patches. Mainline e1000 can't
# probe a modern Linux PHY on the CE4100 MDIO bus without them.
if [ -d "$here/patches" ]; then
  for p in "$here"/patches/*.patch; do
    [ -f "$p" ] || continue
    if ! grep -q "APPLIED: $(basename "$p")" .applied-patches 2>/dev/null; then
      echo "applying $(basename "$p") ..."
      patch -p1 -F0 < "$p"
      echo "APPLIED: $(basename "$p")" >> .applied-patches
    fi
  done
fi

# Optional: drop the GPU driver in as an in-tree DRM driver.
if [ -n "$DRIVER" ]; then
  mkdir -p drivers/gpu/drm/sgx
  cp -a "$DRIVER"/. drivers/gpu/drm/sgx/
  grep -q 'drm/sgx/Kconfig' drivers/gpu/drm/Kconfig || \
    echo 'source "drivers/gpu/drm/sgx/Kconfig"' >> drivers/gpu/drm/Kconfig
  grep -q 'drm/sgx/' drivers/gpu/drm/Makefile || \
    echo 'obj-$(CONFIG_SGX545_CE) += sgx/' >> drivers/gpu/drm/Makefile
fi

make ARCH=x86 i386_defconfig
./scripts/kconfig/merge_config.sh -m .config "$here/revue_ce4100.config"
make ARCH=x86 olddefconfig
make ARCH=x86 -j"$JOBS" $TARGETS

echo "built: $PWD/arch/x86/boot/bzImage"
