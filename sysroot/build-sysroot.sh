#!/bin/sh
# Pack a Debian trixie i386 sysroot with powervr_sgx's Mesa (/opt/sgx) and
# the GLES2 test clients, for a chroot on the Revue's tmpfs. CI only: needs
# docker and sudo.
#
#   build-sysroot.sh <in> <out>
#     <in>   mesa-sgx_*_i386.deb, sgx_eglinfo.c, sgx_readback_deep.c, source.txt
#     <out>  gets sysroot-sgx-i386.tar.gz + .sha256
set -eu
here=$(CDPATH= cd "$(dirname "$0")" && pwd)
in=$(CDPATH= cd "$1" && pwd)
mkdir -p "$2"; out=$(CDPATH= cd "$2" && pwd)

cp "$here/inside.sh" "$in/inside.sh"
docker rm -f sysroot >/dev/null 2>&1 || true
docker run --name sysroot --platform linux/386 -v "$in:/in:ro" \
  i386/debian:trixie-slim sh /in/inside.sh

root=$(mktemp -d)
docker export sysroot | sudo tar -x -C "$root" --numeric-owner
docker rm sysroot >/dev/null
sudo rm -rf "$root/.dockerenv" "$root/in"
sudo cp "$in/source.txt" "$root/etc/sysroot-source.txt"

echo "unpacked: $(sudo du -sm "$root" | cut -f1) MB"
sudo du -sm "$root"/usr/lib/i386-linux-gnu "$root"/opt/sgx "$root"/usr/bin | sort -n
tail -15 "$root/etc/sysroot-packages.txt"

sudo tar -C "$root" --numeric-owner -czf "$out/sysroot-sgx-i386.tar.gz" .
sudo rm -rf "$root"
cd "$out"
sha256sum sysroot-sgx-i386.tar.gz | tee sysroot-sgx-i386.tar.gz.sha256
cp "$in/source.txt" .
ls -l
