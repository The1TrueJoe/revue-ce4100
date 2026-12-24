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
# 64-bit time_t and off_t. The Revue's CMOS clock reads 2064, so every inode
# gets a post-2038 ctime and a 32-bit time_t stat() fails with EOVERFLOW.
CC32="gcc -m32 -D_FILE_OFFSET_BITS=64 -D_TIME_BITS=64"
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
  yes "" | make CC="$CC32" oldconfig >/dev/null
  make CC="$CC32" -j"$JOBS"
  cp busybox "$here/busybox"
  cd "$here"
fi

# 1b. Static 32-bit dropbear (SSH). Pubkey-only — we don't link crypt() so
# password auth is compiled out (sidesteps the Ubuntu runner missing
# libcrypt-dev headers and lets us statically link cleanly).
DBVER="${DBVER:-2022.83}"
if [ ! -x "$here/dropbear" ]; then
  [ -d "dropbear-$DBVER" ] || {
    curl -fLO "https://matt.ucc.asn.au/dropbear/releases/dropbear-$DBVER.tar.bz2"
    tar xf "dropbear-$DBVER.tar.bz2"
  }
  cd "dropbear-$DBVER"
  cat > localoptions.h <<'OPTS'
#define DROPBEAR_SVR_PASSWORD_AUTH 0
#define DROPBEAR_SVR_AUTH_PASSWORD_EMPTY 0
#define DROPBEAR_SVR_PUBKEY_AUTH 1
#define DROPBEAR_CLI_PASSWORD_AUTH 0
OPTS
  CC="$CC32" LDFLAGS="-static" ./configure --host=i686-linux --disable-zlib --disable-syslog
  make CC="$CC32" LDFLAGS="-static" -j"$JOBS" PROGRAMS="dropbear dropbearkey"
  cp dropbear "$here/dropbear"
  cp dropbearkey "$here/dropbearkey"
  cd "$here"
fi

# 2. Root layout.
rm -rf "$root"
mkdir -p "$root"/bin "$root"/sbin "$root"/etc "$root"/proc "$root"/sys \
         "$root"/dev "$root"/lib/modules "$root"/lib/firmware "$root"/opt/gpu
cp "$here/busybox" "$root/bin/busybox"
install -m 0755 "$here/dropbear" "$root/bin/dropbear"
install -m 0755 "$here/dropbearkey" "$root/bin/dropbearkey"
install -m 0755 "$here/init" "$root/init"
install -m 0755 "$here/udhcpc.script" "$root/etc/udhcpc.script"
$CC32 -static -Os -Wall -o "$root/bin/miireg" "$here/miireg.c"

# Minimal passwd/group so dropbear can resolve root.
mkdir -p "$root/root/.ssh"
chmod 700 "$root/root" "$root/root/.ssh"
cat > "$root/etc/passwd" <<'PWD'
root::0:0:root:/root:/bin/sh
PWD
cat > "$root/etc/group" <<'GRP'
root:x:0:
GRP
chmod 644 "$root/etc/passwd" "$root/etc/group"

# dropbear host keys, baked in so they stay the same across boots of one
# image (with only -R they were new every boot and tripped known_hosts).
# DROPBEAR_HOSTKEY_DIR (dropbear_*_host_key files) keeps them the same across
# builds too; otherwise each build generates its own.
mkdir -p "$root/etc/dropbear"
if [ -n "${DROPBEAR_HOSTKEY_DIR:-}" ]; then
  cp "$DROPBEAR_HOSTKEY_DIR"/dropbear_*_host_key "$root/etc/dropbear/"
else
  for t in ed25519 ecdsa; do
    "$here/dropbearkey" -t "$t" -f "$root/etc/dropbear/dropbear_${t}_host_key" >/dev/null
  done
fi
chmod 600 "$root"/etc/dropbear/dropbear_*_host_key
echo "dropbear host keys: $(ls "$root/etc/dropbear" | tr '\n' ' ')"

# Install SSH public keys the dev kernel will accept. Priority:
#   1. $here/authorized_keys        (committed or dropped in locally)
#   2. $AUTHORIZED_KEYS env var     (CI injects from secret / for local builds)
#   3. ~/.ssh/*.pub on the build host (interactive fallback for a dev run)
# If all three are empty, the image boots but SSH will reject every login
# until someone pushes a key via the staging flow.
dst_keys="$root/root/.ssh/authorized_keys"
: > "$dst_keys"
chmod 600 "$dst_keys"
if [ -s "$here/authorized_keys" ]; then
  cat "$here/authorized_keys" >> "$dst_keys"
  echo "authorized_keys: using $here/authorized_keys"
elif [ -n "${AUTHORIZED_KEYS:-}" ]; then
  printf '%s\n' "$AUTHORIZED_KEYS" >> "$dst_keys"
  echo "authorized_keys: using \$AUTHORIZED_KEYS env ($(wc -l <"$dst_keys") lines)"
elif ls "$HOME/.ssh"/*.pub >/dev/null 2>&1; then
  cat "$HOME/.ssh"/*.pub >> "$dst_keys"
  echo "authorized_keys: using host $HOME/.ssh/*.pub ($(wc -l <"$dst_keys") lines)"
else
  echo "authorized_keys: EMPTY — SSH will reject all logins until a key is staged"
fi

# The SGX535 board plan also needs lspci, modinfo, grep, tail, wc and uname.
for a in sh ash ifconfig route udhcpc telnetd insmod modprobe lsmod rmmod \
         modinfo lspci mount umount mkdir ln cat ls dmesg ping sed awk sleep \
         chmod chown grep tail wc uname ip head cut devmem; do
  ln -sf busybox "$root/bin/$a"
done

# 3. Optional: kernel modules + firmware from a kernel build.
[ -n "${MODULES_DIR:-}" ] && cp -a "$MODULES_DIR"/. "$root/lib/modules/" || true
[ -n "${FIRMWARE_DIR:-}" ] && cp -a "$FIRMWARE_DIR"/. "$root/lib/firmware/" || true

# 4. Pack.
( cd "$root" && find . -print0 | cpio --null -o -H newc | gzip -9 ) > "$here/initramfs.cpio.gz"
echo "built: $here/initramfs.cpio.gz ($(wc -c < "$here/initramfs.cpio.gz") bytes)"
