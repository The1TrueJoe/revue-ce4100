#!/usr/bin/env python3
"""
End-to-end warm-jump test in QEMU:  stand-in stock kernel -> ramboot.ko -> modern kernel.

It assembles a tiny stock-side initramfs (static busybox + an init that insmods
ramboot.ko, with the modern vmlinuz/initrd/ramboot.ko baked under /tmp/ramboot),
boots the stand-in stock kernel in QEMU, and succeeds iff the MODERN kernel's
userspace marker appears -- i.e. the jump worked.

Prerequisites (not produced here):
  --stock    a 2.6.35.x i386 kernel bzImage that boots under QEMU as a PC.
             Build a plain linux-2.6.35.14 i386_defconfig with a period gcc
             (~4.x), or use the Revue's own kernel dd'd from flash after root.
  --ramboot  ramboot.ko built to match --stock's vermagic:
             VERMAGIC="<stock vermagic>" sh boot/ramboot/build.sh
  --busybox  a static i686 busybox (initramfs/build-initramfs.sh builds one).

  --kernel / --initrd default to the modern artifacts (as in run_qemu.py).

Example:
  python3 emu/test_warmjump.py \
      --stock /tmp/standin-2.6.35.14-bzImage \
      --ramboot boot/ramboot/ramboot.ko \
      --busybox initramfs/_root/bin/busybox
"""
import argparse
import glob
import os
import shutil
import subprocess
import sys
import tempfile
import time

MARKER = "REVUE-CE4100 RAMBOOT USERSPACE OK"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APPLETS = ["sh", "mount", "insmod", "echo", "cat", "ls", "sync", "sleep", "dmesg"]

STOCK_INIT = """#!/bin/busybox sh
/bin/busybox --install -s /bin 2>/dev/null
mount -t proc none /proc
mount -t sysfs none /sys
echo 4 > /tmp/ramboot/subarch
echo "[stock-standin] insmod ramboot.ko -> warm-jump"
insmod /tmp/ramboot/ramboot.ko || { echo "[stock-standin] insmod failed"; dmesg | tail -n 30; }
# A successful jump never returns; if we are still here, report and halt.
echo "[stock-standin] still alive after insmod (jump did not happen)"
sleep 5
"""


def first_existing(paths):
    for p in paths:
        hits = sorted(glob.glob(p))
        if hits:
            return hits[0]
    return None


def build_stock_initrd(workdir, busybox, modern_kernel, modern_initrd, ramboot_ko):
    root = os.path.join(workdir, "root")
    for d in ("bin", "proc", "sys", "tmp/ramboot"):
        os.makedirs(os.path.join(root, d), exist_ok=True)
    shutil.copy(busybox, os.path.join(root, "bin", "busybox"))
    os.chmod(os.path.join(root, "bin", "busybox"), 0o755)
    for a in APPLETS:
        link = os.path.join(root, "bin", a)
        if not os.path.exists(link):
            os.symlink("busybox", link)
    shutil.copy(modern_kernel, os.path.join(root, "tmp/ramboot/vmlinuz"))
    if modern_initrd:
        shutil.copy(modern_initrd, os.path.join(root, "tmp/ramboot/initrd"))
    shutil.copy(ramboot_ko, os.path.join(root, "tmp/ramboot/ramboot.ko"))
    initp = os.path.join(root, "init")
    with open(initp, "w") as f:
        f.write(STOCK_INIT)
    os.chmod(initp, 0o755)

    out = os.path.join(workdir, "stock-initrd.cpio.gz")
    names = subprocess.run(["find", ".", "-print0"], cwd=root,
                           stdout=subprocess.PIPE, check=True).stdout
    cpio = subprocess.run(["cpio", "-o", "-H", "newc", "--null"], cwd=root,
                          input=names, stdout=subprocess.PIPE, check=True).stdout
    with open(out, "wb") as f:
        f.write(subprocess.run(["gzip", "-9"], input=cpio,
                               stdout=subprocess.PIPE, check=True).stdout)
    return out


def run(cmd, timeout):
    print("+", " ".join(cmd), flush=True)
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         text=True, bufsize=1)
    deadline = time.time() + timeout
    found = False
    try:
        while True:
            if time.time() > deadline:
                print(f"\n[test_warmjump] TIMEOUT after {timeout}s", flush=True)
                break
            line = p.stdout.readline()
            if not line:
                if p.poll() is not None:
                    break
                continue
            sys.stdout.write(line)
            sys.stdout.flush()
            if MARKER in line:
                found = True
                print("\n[test_warmjump] PASS: modern kernel reached userspace "
                      "after the warm-jump", flush=True)
                break
    finally:
        p.terminate()
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--stock", required=True, help="stand-in stock 2.6.35.x bzImage")
    ap.add_argument("--ramboot", required=True, help="ramboot.ko matching --stock vermagic")
    ap.add_argument("--busybox", required=True, help="static i686 busybox")
    ap.add_argument("--kernel", default=None, help="modern bzImage to jump into")
    ap.add_argument("--initrd", default=None, help="modern initramfs")
    ap.add_argument("--qemu", default="qemu-system-i386")
    ap.add_argument("--cpu", default="qemu32,+pae,+nx")
    ap.add_argument("--mem", type=int, default=512)
    ap.add_argument("--timeout", type=int, default=180)
    a = ap.parse_args()

    a.kernel = a.kernel or first_existing([
        os.path.join(ROOT, "bzImage"),
        os.path.join(ROOT, "kernel", "linux-*", "arch", "x86", "boot", "bzImage"),
    ])
    a.initrd = a.initrd or first_existing([
        os.path.join(ROOT, "initramfs", "initramfs.cpio.gz"),
        os.path.join(ROOT, "initramfs.cpio.gz"),
    ])
    for label, path in (("stock", a.stock), ("ramboot", a.ramboot),
                        ("busybox", a.busybox), ("modern kernel", a.kernel)):
        if not path or not os.path.exists(path):
            sys.exit(f"missing {label}: {path}")

    work = tempfile.mkdtemp(prefix="ramboot-warmjump-")
    try:
        stock_initrd = build_stock_initrd(work, a.busybox, a.kernel, a.initrd, a.ramboot)
        cmd = [
            a.qemu, "-M", "pc", "-cpu", a.cpu, "-m", str(a.mem),
            "-kernel", a.stock, "-initrd", stock_initrd,
            "-append", "console=ttyS0,115200 rdinit=/init no_timer_check",
            "-no-reboot", "-nographic", "-display", "none", "-serial", "stdio",
        ]
        ok = run(cmd, a.timeout)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
