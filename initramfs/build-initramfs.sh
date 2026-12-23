#!/bin/sh
# Assemble the revue-ce4100 initramfs (i686, static busybox). Runs in CI or a
# Linux builder, never on the 8 GB Mac. Produces initramfs.cpio.gz.
#
#   ./build-initramfs.sh
#   MODULES_DIR=<kbuild>/lib/modules FIRMWARE_DIR=<fw> ./build-initramfs.sh
set -eu

BBVER="${BBVER:-1.36.1}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
here=$(CDPATH= cd "$(dirname "$0")" && pwd)
root="$here/root"
cd "$here"

# 1. Static 32-bit busybox.
if [ ! -x "$here/busybox" ]; then
  [ -d "busybox-$BBVER" ] || {
    curl -fLO "https://busybox.net/downloads/busybox-$BBVER.tar.bz2"
    tar xf "busybox-$BBVER.tar.bz2"
  }
  cd "busybox-$BBVER"
  make defconfig
  sed -i 's/# CONFIG_STATIC is not set/CONFIG_STATIC=y/' .config
  sed -i 's/^CONFIG_TC=y/# CONFIG_TC is not set/' .config   # tc fails to build
  yes "" | make CC="gcc -m32" oldconfig >/dev/null
  make CC="gcc -m32" -j"$JOBS"
  cp busybox "$here/busybox"
  cd "$here"
fi

# 2. Root layout.
rm -rf "$root"
mkdir -p "$root"/bin "$root"/sbin "$root"/etc "$root"/proc "$root"/sys \
         "$root"/dev "$root"/lib/modules "$root"/lib/firmware "$root"/opt/gpu
cp "$here/busybox" "$root/bin/busybox"
install -m 0755 "$here/init" "$root/init"
install -m 0755 "$here/udhcpc.script" "$root/etc/udhcpc.script"

# The SGX535 board plan also needs lspci, modinfo, grep, tail, wc and uname.
for a in sh ash ifconfig route udhcpc telnetd insmod modprobe lsmod rmmod \
         modinfo lspci mount umount mkdir ln cat ls dmesg ping sed awk sleep \
         grep tail wc uname; do
  ln -sf busybox "$root/bin/$a"
done

# 3. Optional: kernel modules + firmware from a kernel build.
[ -n "${MODULES_DIR:-}" ] && cp -a "$MODULES_DIR"/. "$root/lib/modules/" || true
[ -n "${FIRMWARE_DIR:-}" ] && cp -a "$FIRMWARE_DIR"/. "$root/lib/firmware/" || true

# 4. Pack.
( cd "$root" && find . -print0 | cpio --null -o -H newc | gzip -9 ) > "$here/initramfs.cpio.gz"
echo "built: $here/initramfs.cpio.gz ($(wc -c < "$here/initramfs.cpio.gz") bytes)"
