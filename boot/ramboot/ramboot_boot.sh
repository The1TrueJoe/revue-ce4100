#!/bin/sh
# ramboot_boot.sh - stage artifacts and warm-jump, on the ROOTED stock Revue.
#
# Stage first (from the dev host, over adb/scp):
#   /tmp/ramboot/vmlinuz      modern relocatable x86 bzImage   (required)
#   /tmp/ramboot/ramboot.ko   freestanding warm-jump module    (required)
#   /tmp/ramboot/initrd       initramfs cpio.gz                (optional)
#   /tmp/ramboot/cmdline      kernel command line              (optional)
#   /tmp/ramboot/ce4100.dtb   CE4100 device tree blob          (optional)
#
# Usage:  sh ramboot_boot.sh            # DRY RUN: stage+validate, no jump (safe)
#         sh ramboot_boot.sh jump       # real warm-jump (console switches to the new kernel)
#
# The module reads e820 from /proc/iomem itself, so no awk/host tools are needed.
set -u
# Some callers (nandpwn's exec'd shell) start with a sparse env; make sure the
# box's standard binaries are reachable.
PATH=${PATH:-}:/sbin:/vendor/bin:/system/sbin:/bin:/usr/bin:/system/bin:/system/xbin
export PATH
RB=${RB:-/tmp/ramboot}
MODE=${1:-dryrun}

[ -f "$RB/vmlinuz" ]    || { echo "missing $RB/vmlinuz"; exit 1; }
[ -f "$RB/ramboot.ko" ] || { echo "missing $RB/ramboot.ko"; exit 1; }

# Intel CE4100 subarch (X86_SUBARCH_CE4100 = 4) so the modern kernel picks the
# CE4100 platform. Host bridge is 8086:0708 on this family.
echo 4 > "$RB/subarch"

if [ "$MODE" = jump ]; then
	rm -f "$RB/dryrun"
	echo "[ramboot] MODE=jump — warm-jumping into the staged kernel"
else
	: > "$RB/dryrun"
	echo "[ramboot] MODE=dryrun — will stage, validate and return to stock OS"
fi

# The module filp_open()'s files under /tmp/ramboot/ (compile-time path).
# If RB is elsewhere (e.g. /data/local/tmp/ramboot on Android), symlink each
# staged file into /tmp/ramboot/ so the hardcoded paths still resolve.
# /tmp is /var/tmp on the Revue's stock image, writable by root.
if [ "$RB" != "/tmp/ramboot" ]; then
	mkdir -p /tmp/ramboot
	for f in vmlinuz initrd cmdline e820 subarch ce4100.dtb dryrun ramboot.ko; do
		if [ -e "$RB/$f" ]; then
			rm -f "/tmp/ramboot/$f"
			ln -s "$RB/$f" "/tmp/ramboot/$f" 2>/dev/null \
				|| cp "$RB/$f" "/tmp/ramboot/$f"
		fi
	done
	echo "[ramboot] mirrored $RB -> /tmp/ramboot (module reads from the latter)"
fi

# Verbose kernel log + free RAM for a clean contiguous allocation.
echo "8 4 1 7" > /proc/sys/kernel/printk 2>/dev/null || true
sync
echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true

echo "[ramboot] staged:"; ls -l "$RB" 2>&1 || true
echo "[ramboot] insmod ramboot.ko ..."
if ! insmod "$RB/ramboot.ko"; then
	# Dry run returns an error code by design (nothing jumped); real failures
	# also land here. Show the kernel log either way.
	echo "[ramboot] insmod returned non-zero; recent dmesg:"
	dmesg | tail -n 25
	rmmod ramboot 2>/dev/null || true
	exit 0
fi
# A successful real jump never returns here (control left for the new kernel).
echo "[ramboot] insmod returned 0 (unexpected for a jump); dmesg:"
dmesg | tail -n 25
