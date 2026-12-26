#!/bin/sh
# Runs inside i386/debian:trixie-slim: install the sgx Mesa deb, build the
# test clients, then strip the build deps, docs, locales and apt.
set -eu
export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
  /in/mesa-sgx_*_i386.deb mesa-utils-bin \
  gcc libc6-dev libegl-dev libgles-dev

for c in sgx_eglinfo sgx_readback_deep; do
  gcc -O2 -Wall -o /usr/local/bin/$c /in/$c.c -lEGL -lGLESv2
done

apt-get purge -y --auto-remove gcc libc6-dev libegl-dev libgles-dev

# Every client and the sgx vendor must resolve against what's left.
miss=$(ldd /usr/local/bin/sgx_* /opt/sgx/lib/i386-linux-gnu/*.so* \
  /opt/sgx/lib/i386-linux-gnu/*/*.so 2>&1 | grep 'not found' || true)
[ -z "$miss" ] || { echo "unresolved: $miss" >&2; exit 1; }
command -v eglinfo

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
