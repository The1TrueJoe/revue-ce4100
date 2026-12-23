#!/bin/sh
# Build the revue-ce4100 i686 kernel. Runs in CI or on a Linux builder, never
# on the 8 GB Mac. Produces arch/x86/boot/bzImage plus modules.
#
#   KVER=7.1.8 ./build.sh
#   DRIVER=/path/to/powervr_sgx ./build.sh   # drop the GPU driver in-tree
#   MODULES_OUT=/path/to/stage ./build.sh     # also modules_install there
set -eu

KVER="${KVER:-7.1.8}"
KSRC="${KSRC:-linux-$KVER}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
DRIVER="${DRIVER:-}"          # a powervr_sgx checkout (its root), optional
MODULES_OUT="${MODULES_OUT:-}"
TARGETS="${TARGETS:-bzImage modules}"   # CI sets TARGETS=bzImage for a quick config check

here=$(CDPATH= cd "$(dirname "$0")" && pwd)

if [ ! -d "$KSRC" ]; then
  curl -fLO "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-$KVER.tar.xz"
  tar xf "linux-$KVER.tar.xz"
fi
cd "$KSRC"

# Optional: drop powervr_sgx in as an in-tree DRM driver, the way its own CI
# does (drm/ci/cedarview-kernel.sh): a copy, compat.sh for this kernel, and the
# Kconfig and Makefile lines.
frags="$here/revue_ce4100.config"
if [ -n "$DRIVER" ]; then
  [ -f "$DRIVER/drm/powervr_sgx/Kconfig" ] || { echo "DRIVER=$DRIVER: no drm/powervr_sgx" >&2; exit 1; }
  rm -rf drivers/gpu/drm/powervr_sgx
  cp -RL "$DRIVER/drm/powervr_sgx" drivers/gpu/drm/powervr_sgx
  sh "$DRIVER/drm/ci/compat.sh" "$PWD" "$PWD/drivers/gpu/drm/powervr_sgx"
  grep -q powervr_sgx drivers/gpu/drm/Kconfig ||
    printf '\nsource "drivers/gpu/drm/powervr_sgx/Kconfig"\n' >> drivers/gpu/drm/Kconfig
  grep -q powervr_sgx drivers/gpu/drm/Makefile ||
    printf '\nobj-$(CONFIG_DRM_POWERVR_SGX) += powervr_sgx/\n' >> drivers/gpu/drm/Makefile
  frags="$frags $here/powervr_sgx.config"
fi

make ARCH=x86 i386_defconfig
./scripts/kconfig/merge_config.sh -m .config $frags
make ARCH=x86 olddefconfig
if [ -n "$DRIVER" ]; then
  for want in CONFIG_DRM_POWERVR_SGX=m CONFIG_DRM_POWERVR_SGX_SGX535=y CONFIG_DEBUG_FS=y; do
    grep -qx "$want" .config || { echo "build.sh: $want didn't survive olddefconfig" >&2; exit 1; }
  done
fi
make ARCH=x86 -j"$JOBS" $TARGETS
[ -z "$MODULES_OUT" ] || make ARCH=x86 modules_install INSTALL_MOD_PATH="$MODULES_OUT"

echo "built: $PWD/arch/x86/boot/bzImage"
