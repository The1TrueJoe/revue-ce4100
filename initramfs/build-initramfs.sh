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

# 1b. Static 32-bit dropbear (SSH). Used instead of telnetd for the dev shell.
DBVER="${DBVER:-2022.83}"
if [ ! -x "$here/dropbear" ]; then
  [ -d "dropbear-$DBVER" ] || {
    curl -fLO "https://matt.ucc.asn.au/dropbear/releases/dropbear-$DBVER.tar.bz2"
    tar xf "dropbear-$DBVER.tar.bz2"
  }
  cd "dropbear-$DBVER"
  # Allow blank-password root login — this image lives only in RAM on a LAN
  # dev board. Shrink the feature set to what the init needs.
  sed -i 's|^#define DROPBEAR_SVR_PASSWORD_AUTH .*|#define DROPBEAR_SVR_PASSWORD_AUTH 1|' default_options.h || true
  cat >> default_options.h <<'OPTS'
#undef DROPBEAR_SVR_PASSWORD_AUTH
#define DROPBEAR_SVR_PASSWORD_AUTH 1
#undef DROPBEAR_SVR_PUBKEY_AUTH
#define DROPBEAR_SVR_PUBKEY_AUTH 1
#undef DROPBEAR_SVR_AUTH_PASSWORD_EMPTY
#define DROPBEAR_SVR_AUTH_PASSWORD_EMPTY 1
OPTS
  CC="gcc -m32" LDFLAGS="-static" ./configure --host=i686-linux --disable-zlib --disable-syslog
  make CC="gcc -m32" LDFLAGS="-static" -j"$JOBS" PROGRAMS="dropbear dbclient dropbearkey scp"
  cp dropbear "$here/dropbear"
  cd "$here"
fi

# 2. Root layout.
rm -rf "$root"
mkdir -p "$root"/bin "$root"/sbin "$root"/etc "$root"/proc "$root"/sys \
         "$root"/dev "$root"/lib/modules "$root"/lib/firmware "$root"/opt/gpu
cp "$here/busybox" "$root/bin/busybox"
install -m 0755 "$here/dropbear" "$root/bin/dropbear"
install -m 0755 "$here/init" "$root/init"
install -m 0755 "$here/udhcpc.script" "$root/etc/udhcpc.script"

# Minimal passwd/group so dropbear can resolve root.
mkdir -p "$root/root"
cat > "$root/etc/passwd" <<'PWD'
root::0:0:root:/root:/bin/sh
PWD
cat > "$root/etc/group" <<'GRP'
root:x:0:
GRP
chmod 644 "$root/etc/passwd" "$root/etc/group"

# The SGX535 board plan also needs lspci, modinfo, grep, tail, wc and uname.
for a in sh ash ifconfig route udhcpc telnetd insmod modprobe lsmod rmmod \
         modinfo lspci mount umount mkdir ln cat ls dmesg ping sed awk sleep \
         chmod chown grep tail wc uname; do
  ln -sf busybox "$root/bin/$a"
done

# 3. Optional: kernel modules + firmware from a kernel build.
[ -n "${MODULES_DIR:-}" ] && cp -a "$MODULES_DIR"/. "$root/lib/modules/" || true
[ -n "${FIRMWARE_DIR:-}" ] && cp -a "$FIRMWARE_DIR"/. "$root/lib/firmware/" || true

# 4. Pack.
( cd "$root" && find . -print0 | cpio --null -o -H newc | gzip -9 ) > "$here/initramfs.cpio.gz"
echo "built: $here/initramfs.cpio.gz ($(wc -c < "$here/initramfs.cpio.gz") bytes)"
