#!/bin/sh
# Build the revue-ce4100 i686 kernel. Runs in CI or on a Linux builder, never
# on the 8 GB Mac. Produces arch/x86/boot/bzImage plus modules.
#
#   ./build.sh                          # Linux 7.3.3, the main kernel
#   KVER=4.14.336 ./build.sh            # the 4.14 fallback (first to boot)
#   DRIVER=/path/to/powervr_sgx ./build.sh    # powervr_sgx in tree (=m), 7.x
#   MODULES_OUT=/path/to/stage ./build.sh     # also modules_install there
#   KBUILD_OUT=/path/to/kbuild ./build.sh     # external-module build tree
#
# Carried patches live in patches/<major.minor>/ (patches/7.3, patches/4.14).
set -eu

KVER="${KVER:-7.3.3}"
KSRC="${KSRC:-linux-$KVER}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
DRIVER="${DRIVER:-}"          # a powervr_sgx checkout (its root), optional
MODULES_OUT="${MODULES_OUT:-}"
KBUILD_OUT="${KBUILD_OUT:-}"
TARGETS="${TARGETS:-bzImage modules}"

here=$(CDPATH= cd "$(dirname "$0")" && pwd)
series=$(echo "$KVER" | cut -d. -f1-2)

if [ ! -d "$KSRC" ]; then
  curl -fLO "https://cdn.kernel.org/pub/linux/kernel/v${KVER%%.*}.x/linux-$KVER.tar.xz"
  tar xf "linux-$KVER.tar.xz"
fi
cd "$KSRC"

[ -d "$here/patches/$series" ] || { echo "no patches/$series for $KVER" >&2; exit 1; }
for p in "$here/patches/$series"/*.patch; do
  [ -f "$p" ] || continue
  echo "applying $series/$(basename "$p")"
  patch -p1 -F0 < "$p"
done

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

# Never build the kernel with -fcommon: x86's linker script has no
# *(COMMON), so COMMON symbols land after __bss_stop and head_32.S never
# zeroes them (they keep decompressor leftovers, and the kernel dies
# before any console). The bss check after the build enforces this.

make ARCH=x86 i386_defconfig
./scripts/kconfig/merge_config.sh -m .config $frags
# REVUE_PROBE=1: hardware-only bisect build (4.14 patch 0012). Spins forever
# on a box without the CE4100 UART, so never use it for QEMU.
if [ "${REVUE_PROBE:-0}" = 1 ]; then
  [ "$series" = 4.14 ] || { echo "REVUE_PROBE needs KVER 4.14.x" >&2; exit 1; }
  echo "CONFIG_REVUE_EARLY_UART_PROBE=y" > probe.config
  ./scripts/kconfig/merge_config.sh -m .config probe.config
fi
# 4.14 has no intel_idle.states_off to keep C2 and deeper off by default.
if [ "$series" = 4.14 ]; then
  echo "# CONFIG_INTEL_IDLE is not set" > idle.config
  ./scripts/kconfig/merge_config.sh -m .config idle.config
fi
make ARCH=x86 olddefconfig

need="CONFIG_X86_INTEL_CE=y CONFIG_OF=y CONFIG_RELOCATABLE=y CONFIG_MODULES=y CONFIG_MODULE_UNLOAD=y CONFIG_DRM=y CONFIG_E1000=y CONFIG_NETCONSOLE=y CONFIG_DEVTMPFS=y CONFIG_HIGHMEM4G=y CONFIG_HPET_TIMER=y CONFIG_HPET_EMULATE_RTC=y CONFIG_X86_IO_APIC=y CONFIG_IKCONFIG_PROC=y"
[ "$series" = 4.14 ] || need="$need CONFIG_INTEL_IDLE=y"
[ -n "$DRIVER" ] && need="$need CONFIG_DRM_POWERVR_SGX=m CONFIG_DRM_POWERVR_SGX_SGX535=y CONFIG_DEBUG_FS=y"
for want in $need; do
  grep -qx "$want" .config || { echo "build.sh: $want didn't survive olddefconfig" >&2; exit 1; }
done
for bad in CONFIG_RTC_SYSTOHC CONFIG_RANDOMIZE_BASE CONFIG_PARAVIRT CONFIG_X86_PAE CONFIG_SMP CONFIG_MODULE_SIG; do
  ! grep -qx "$bad=y" .config || { echo "build.sh: $bad must be off" >&2; exit 1; }
done

echo "=== effective .config (platform/console/GPU) ==="
grep -E "^(# )?CONFIG_(SERIAL_8250|SERIAL_EARLYCON|EARLY_PRINTK|CMDLINE|RELOCATABLE|RANDOMIZE_BASE|PHYSICAL_START|PARAVIRT|HYPERVISOR_GUEST|X86_PAE|HIGHMEM4G|VMSPLIT_[0-9A-Z_]+|X86_INTEL_CE|OF|OF_EARLY_FLATTREE|ACPI|HPET|HPET_TIMER|HPET_EMULATE_RTC|RTC_SYSTOHC|RTC_HCTOSYS|X86_UP_APIC|X86_UP_IOAPIC|X86_IO_APIC|HZ|PREEMPT[A-Z_]*|CPU_IDLE|INTEL_IDLE|IKCONFIG[A-Z_]*|REVUE_EARLY_UART_PROBE|DRM|DRM_EXEC|DRM_GPUVM|DRM_SCHED|DRM_GEM_SHMEM_HELPER|DRM_POWERVR_SGX[A-Z0-9_]*|FW_LOADER|DMA_SHARED_BUFFER|SYNC_FILE|AUXILIARY_BUS|DEVTMPFS|MODULE_SIG[A-Z_]*|E1000)\b" .config || true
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

# ramboot runs the bzImage at 0x02000000 with the initrd at 0x08000000: the
# kernel's init_size (setup header 0x260) must fit in those 96 MiB.
init_size=$(od -An -tu4 -j $((0x260)) -N4 arch/x86/boot/bzImage | tr -d ' ')
echo "bzImage init_size: $init_size bytes ($((init_size >> 20)) MiB)"
[ "$init_size" -le $((0x08000000 - 0x02000000)) ] ||
  { echo "build.sh: init_size overlaps ramboot's initrd at 0x08000000" >&2; exit 1; }

if [ -n "$MODULES_OUT" ]; then
  make ARCH=x86 INSTALL_MOD_PATH="$MODULES_OUT" INSTALL_MOD_STRIP=1 modules_install
  rm -f "$MODULES_OUT"/lib/modules/*/build "$MODULES_OUT"/lib/modules/*/source
fi
# Build tree for out-of-tree modules against this exact kernel:
#   make -C <kbuild> ARCH=x86 M=<powervr_sgx>/drm/powervr_sgx CONFIG_DRM_POWERVR_SGX=m modules
if [ -n "$KBUILD_OUT" ]; then
  [ -f scripts/package/install-extmod-build ] || { echo "no install-extmod-build in $KVER" >&2; exit 1; }
  rm -rf "$KBUILD_OUT"
  srctree=. SRCARCH=x86 CC=gcc HOSTCC=gcc MAKE=make \
    sh scripts/package/install-extmod-build "$KBUILD_OUT"
  cp .config "$KBUILD_OUT/.config"
fi

echo "built: $PWD/arch/x86/boot/bzImage"
