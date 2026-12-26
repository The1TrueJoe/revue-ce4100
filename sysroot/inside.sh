#!/bin/sh
# Runs inside i386/debian:trixie-slim: install the sgx Mesa deb, build the
# test clients, then strip the build deps, docs, locales and apt.
set -eu
export DEBIAN_FRONTEND=noninteractive

# mesa-sgx brings its own libgbm and is the only EGL/GLX vendor here: stand
# in for Debian's libgbm1 and Mesa vendors, which pull in libgallium + LLVM.
mkdir -p /tmp/prov/DEBIAN
cat > /tmp/prov/DEBIAN/control <<EOF
Package: sgx-vendor-provides
Version: 1
Architecture: i386
Maintainer: revue-ce4100 CI <ci@localhost>
Provides: libgbm1, libegl-mesa0, libglx-mesa0, libglx-vendor, libegl-vendor
Conflicts: libgbm1, mesa-libgallium, libglx-mesa0, libegl-mesa0
Description: mesa-sgx stands in for Debian's gbm and Mesa vendors
EOF
dpkg-deb -b /tmp/prov /tmp/prov.deb
dpkg -i /tmp/prov.deb
# Left alone, apt swaps the stand-in out for the real ones.
cat > /etc/apt/preferences.d/no-debian-mesa <<EOF
Package: libgbm1 mesa-libgallium libglx-mesa0 libegl-mesa0 libgl1-mesa-dri libllvm19
Pin: version *
Pin-Priority: -1
EOF

apt-get update
apt-get install -y --no-install-recommends \
  /in/mesa-sgx_*_i386.deb mesa-utils-bin \
  libxcb-shm0 libxcb-glx0 \
  gcc libc6-dev libegl-dev libgles-dev

for src in /in/*.c; do
  c=$(basename "$src" .c)
  gcc -O2 -Wall -o /usr/local/bin/$c "$src" -lEGL -lGLESv2
done

apt-get purge -y --auto-remove gcc libc6-dev libegl-dev libgles-dev

# dEQP dlopens the unversioned names, which went with the -dev packages.
ln -sf libEGL.so.1 /usr/lib/i386-linux-gnu/libEGL.so
ln -sf libGLESv2.so.2 /usr/lib/i386-linux-gnu/libGLESv2.so

# Debian ships these with a triplet suffix (mesa-utils adds the plain names).
for b in eglinfo es2_info es2tri; do
  ln -sf $b.i386-linux-gnu /usr/bin/$b
done

# Every client and every /opt/sgx library must resolve against what's left.
# ldd went with libc-dev-bin, so trace with the loader the way ldd does; a
# trace that fails or never reaches libc counts as unresolved.
bad=0
for f in /usr/local/bin/sgx_* /usr/bin/eglinfo.i386-linux-gnu \
    /opt/sgx/lib/i386-linux-gnu/*.so* /opt/sgx/lib/i386-linux-gnu/*/*.so; do
  [ -L "$f" ] && continue
  out=$(LD_TRACE_LOADED_OBJECTS=1 /lib/ld-linux.so.2 "$f" 2>&1) || {
    echo "$f: trace failed: $out" >&2; bad=1; continue; }
  case $out in *"not found"*) echo "$f: $out" | grep 'not found' >&2; bad=1 ;; esac
  case $out in *libc.so.6*) ;; *) echo "$f: no libc in trace: $out" >&2; bad=1 ;; esac
  echo "ok $f ($(echo "$out" | wc -l) libs)"
done
[ $bad = 0 ] || exit 1
! dpkg -s libllvm19 >/dev/null 2>&1 || { echo "libllvm19 got in" >&2; exit 1; }

dpkg-query -W -f '${Installed-Size}\t${Package}\t${Version}\n' | sort -n \
  > /etc/sysroot-packages.txt

apt-get clean
rm -rf /var/lib/apt/lists/* /var/cache/apt/* /var/log/* \
  /usr/share/doc/* /usr/share/man/* /usr/share/info/* /usr/share/locale/*
dpkg --purge apt
for p in $(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' \
    'libapt-pkg*' sqv gpgv debian-archive-keyring 2>/dev/null | awk '$1 == "ii" { print $2 }'); do
  dpkg --purge "$p"
done
rm -rf /var/lib/apt /var/cache/apt /etc/apt
