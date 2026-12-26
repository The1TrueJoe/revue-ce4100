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
  # Full modutils: modprobe follows modules.dep. The small one insmods a
  # module before its deps and the kernel logs every unresolved symbol.
  sed -i 's/^CONFIG_MODPROBE_SMALL=y/# CONFIG_MODPROBE_SMALL is not set/' .config
  yes "" | make CC="$CC32" oldconfig >/dev/null
  make CC="$CC32" -j"$JOBS"
  grep -qx "# CONFIG_MODPROBE_SMALL is not set" .config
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

# SSH public keys the image accepts, all of them, once each:
#   1. $here/ssh/authorized_keys    (committed)
#   2. $here/authorized_keys        (local, gitignored)
#   3. $AUTHORIZED_KEYS             (CI: the repo owner's GitHub keys)
#   4. ~/.ssh/*.pub on the build host, only if 1-3 are all empty
dst_keys="$root/root/.ssh/authorized_keys"
keys_in=$(mktemp)
for f in "$here/ssh/authorized_keys" "$here/authorized_keys"; do
  if [ -s "$f" ]; then cat "$f" >> "$keys_in"; fi
done
[ -n "${AUTHORIZED_KEYS:-}" ] && printf '%s\n' "$AUTHORIZED_KEYS" >> "$keys_in"
if ! grep -q . "$keys_in" && ls "$HOME/.ssh"/*.pub >/dev/null 2>&1; then
  cat "$HOME/.ssh"/*.pub >> "$keys_in"
fi
grep -v '^[[:space:]]*$' "$keys_in" | awk '!seen[$0]++' > "$dst_keys" || true
rm -f "$keys_in"
chmod 600 "$dst_keys"
echo "authorized_keys: $(wc -l < "$dst_keys") keys"

# Build time, for init to set the clock from (the CMOS is past 2038).
date -u +%s > "$root/etc/build-epoch"

# Every busybox applet, as a link in /bin (nothing we install is replaced).
applets=$("$here/busybox" --list)
[ "$(printf '%s\n' "$applets" | wc -l)" -gt 100 ] || { echo "busybox --list: too few applets" >&2; exit 1; }
for a in $applets; do
  [ -e "$root/bin/$a" ] || ln -s busybox "$root/bin/$a"
done
echo "busybox: $(find "$root/bin" -type l | wc -l) applet links"

# 3. Optional: kernel modules + firmware from a kernel build.
[ -n "${MODULES_DIR:-}" ] && cp -a "$MODULES_DIR"/. "$root/lib/modules/" || true
[ -n "${FIRMWARE_DIR:-}" ] && cp -a "$FIRMWARE_DIR"/. "$root/lib/firmware/" || true

# 4. Pack, every entry root:root (dropbear rejects keys in a ~ it doesn't own).
( cd "$root" && find . -print0 | cpio --null -o -H newc -R 0:0 | gzip -9 ) > "$here/initramfs.cpio.gz"
echo "built: $here/initramfs.cpio.gz ($(wc -c < "$here/initramfs.cpio.gz") bytes)"
