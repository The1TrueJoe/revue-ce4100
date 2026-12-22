#!/bin/sh
# Build the freestanding ramboot.ko for the stock Revue 2.6.35.14 SMP kernel.
# No kernel source tree required. Runs on any Linux with a 32-bit-capable gcc
# (Ubuntu: apt-get install gcc-multilib). Do NOT run on the dev Mac.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/ramboot.c"
OBJ="${TMPDIR:-/tmp}/ramboot.o"
OUT="$HERE/ramboot.ko"
CC=${CC:-gcc}

# The only symbols ramboot.ko may import are these stock EXPORT_SYMBOL()s.
ALLOWED='printk|filp_open|filp_close|kernel_read|__get_free_pages|free_pages'

CFLAGS="-m32 -mregparm=3 -march=i686 -O2 -Wall -Wextra \
	-ffreestanding -fno-pic -fno-pie -fno-stack-protector \
	-fno-asynchronous-unwind-tables -fno-unwind-tables"

# Optional vermagic override for a QEMU stand-in kernel (VERMAGIC="2.6.x ... ").
# Kept in its own arg so embedded spaces survive word-splitting.
if [ -n "${VERMAGIC:-}" ]; then
	"$CC" $CFLAGS -DRAMBOOT_VERMAGIC="\"$VERMAGIC\"" -c "$SRC" -o "$OBJ"
else
	"$CC" $CFLAGS -c "$SRC" -o "$OBJ"
fi

# -r keeps it relocatable; the stock loader resolves imports at insmod.
ld -m elf_i386 -r "$OBJ" -o "$OUT"
rm -f "$OBJ"

echo "=== built $OUT ==="
ls -l "$OUT"

# Fail if anything beyond the allowed kernel symbols is undefined (e.g. a
# 64-bit libgcc helper that the stock kernel would not resolve at insmod).
UND=$(nm "$OUT" | awk '$1=="U"{print $2}' | grep -Ev "^($ALLOWED)$" || true)
if [ -n "$UND" ]; then
	echo "ERROR: unexpected undefined symbols (would fail insmod):" >&2
	echo "$UND" >&2
	exit 1
fi

# Confirm the hand-crafted sections the stock loader checks are present.
readelf -SW "$OUT" | grep -E 'gnu.linkonce.this_module|modinfo' || {
	echo "ERROR: missing this_module/.modinfo section" >&2; exit 1; }
echo "--- .modinfo ---"
readelf -p .modinfo "$OUT"
echo "OK"
